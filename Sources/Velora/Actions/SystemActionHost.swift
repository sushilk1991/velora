import AppKit
import ApplicationServices
import Foundation

enum ActionTypingProgress {
    /// Exact Action-owned text that must precede the next typing chunk. Invalid
    /// progress—including a UTF-16 offset inside a surrogate pair—fails closed.
    static func expectedDraft(
        priorDraft: String,
        insertion: String,
        postedUTF16Units: Int
    ) -> String? {
        let insertionUnits = Array(insertion.utf16)
        guard postedUTF16Units >= 0,
              postedUTF16Units <= insertionUnits.count else { return nil }
        let prefixUnits = Array(insertionUnits.prefix(postedUTF16Units))
        let prefix = String(decoding: prefixUnits, as: UTF16.self)
        guard Array(prefix.utf16) == prefixUnits else { return nil }
        return priorDraft + prefix
    }
}

/// One action's typing capability. Once exact target proof is requested,
/// losing that element cannot reopen generic focused-field capture.
struct ActionTextTargetState {
    private(set) var target: ScreenKeystrokeStreamTarget?
    private(set) var draft = ""
    private var verificationRequired = false

    var mayCaptureGeneric: Bool { !verificationRequired }

    mutating func reset() {
        target = nil
        draft = ""
        verificationRequired = false
    }

    mutating func requireVerification() {
        verificationRequired = true
    }

    mutating func pin(_ target: ScreenKeystrokeStreamTarget) {
        verificationRequired = true
        self.target = target
        draft = ""
    }

    mutating func repin(
        _ candidate: ScreenKeystrokeStreamTarget,
        owns: (String, ScreenKeystrokeStreamTarget) -> Bool
    ) {
        let prior = target
        let priorDraft = draft
        pin(candidate)
        guard let prior, !priorDraft.isEmpty,
              prior.bundleID == candidate.bundleID,
              CFEqual(prior.element, candidate.element),
              owns(priorDraft, prior) else { return }
        target = prior
        draft = priorDraft
    }

    mutating func captureGeneric(_ target: ScreenKeystrokeStreamTarget) {
        guard mayCaptureGeneric else { return }
        self.target = target
        draft = ""
    }

    mutating func updateDraft(_ draft: String) {
        self.draft = draft
    }

    mutating func clearTarget() {
        target = nil
        draft = ""
    }
}

/// The real machine behind `ActionExecutor`.
///
/// Two macOS behaviours shape this file:
///
/// * **Activation is advisory.** Since macOS 14 `activate()` is a request the
///   current app can decline, so every launch is followed by a polled
///   `wait_frontmost` rather than an assumption. `yieldActivation` is what makes
///   the request likely to be granted from a menubar app.
/// * **Electron builds their accessibility tree lazily.** Slack, WhatsApp and
///   friends expose nothing until an assistive client asks, so
///   `enableAccessibility` sets `AXManualAccessibility`. That call returns
///   `kAXErrorAttributeUnsupported` on builds where it nonetheless works
///   (electron#37465), so the result is ignored and the tree is re-read to
///   check — never branch on its error code.
final class SystemActionHost: ActionHost {
    private static let mayAskForBrowserAutomation = false
    /// Seconds a get-URL Apple Event may wait for the browser to accept it.
    private static let urlEventTimeout: TimeInterval = 2

    private let inserter: TextInserter
    private let browserPageOverride: ((Bool) -> BrowserPageCache.Entry?)?
    private let shellAccessAllowed: () -> Bool
    private var accessibilityEnabledPIDs = Set<pid_t>()
    /// Exact AX field and exact text written by this Action invocation. The
    /// field survives planner turns, but is reset before the next user action.
    private var targetState = ActionTextTargetState()
    private var actionUISnapshot: ScreenActionUISnapshot?
    private var actionUISnapshotPID: pid_t = 0
    /// Sticky `find_ui` query, bound to the exact process and AX window it
    /// was issued against. Any other app or window clears it.
    private struct FindQuery {
        let text: String
        let pid: pid_t
        let window: AXUIElement
    }
    private var findQuery: FindQuery?
    /// Set when a resolved menu command's AXPress reported an error. The
    /// command may already have run (an item that opens a modal times the
    /// press out), so the action ends instead of letting the planner press
    /// it again, as the background host does.
    private var menuCommandFailure: String?

    var actionFailureReason: String? { menuCommandFailure }
    var shellAccessEnabled: Bool { shellAccessAllowed() }

    init(
        inserter: TextInserter,
        browserPageOverride: ((Bool) -> BrowserPageCache.Entry?)? = nil,
        shellAccessAllowed: @escaping () -> Bool = { false }
    ) {
        self.inserter = inserter
        self.browserPageOverride = browserPageOverride
        self.shellAccessAllowed = shellAccessAllowed
    }

    func beginActionInputSession(command _: String) {
        targetState.reset()
        actionUISnapshot = nil
        findQuery = nil
        menuCommandFailure = nil
    }

    func endActionInputSession() {
        targetState.reset()
        actionUISnapshot = nil
        findQuery = nil
        menuCommandFailure = nil
    }

    private func clearActionTextState() {
        targetState.clearTarget()
    }

    private func expectedBundle(_ expected: String?, matches actual: String) -> Bool {
        guard let expected, !expected.isEmpty else { return true }
        return expected == actual
    }

    private func actionDraftIsOwned(
        _ draft: String,
        target: ScreenKeystrokeStreamTarget,
        waitingUpTo timeout: TimeInterval
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        repeat {
            if ScreenContext.keystrokeStreamOwnsDraft(draft, target: target) {
                return true
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.01)
        } while true
    }

    /// Runs `work` on the main thread and returns its result.
    ///
    /// The executor runs on a background queue so its waits (activation
    /// polling, per-chunk typing) never block the UI — but AppKit activation is
    /// main-thread-only, so every AppKit touch hops back. Safe from a
    /// background queue because the main queue is never waiting on the
    /// executor: `ActionCoordinator` dispatches the run and returns.
    private func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    // MARK: - Apps

    func openApp(named name: String) -> String? {
        clearActionTextState()
        return onMain {
            // Prefer an already-running app: it is the one with the user's windows.
            let running = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.localizedName != nil
            }
            if let index = AppMatcher.bestMatch(
                for: name, in: running.map { $0.localizedName ?? "" }) {
                let found = running[index]
                // Only an automation tool's copies run: start the user's own.
                if let bundleID = found.bundleIdentifier,
                   let bundleURL = found.bundleURL,
                   AppCopies.onlyAutomation(bundleID: bundleID) {
                    self.openNewCopy(at: bundleURL, opening: [])
                    return found.localizedName
                }

                // Several copies of one app: the one the user touched last.
                let app = AppCopies.latest(of: found)
                self.activate(app)
                self.enableAccessibility(for: app)
                return app.localizedName
            }
            guard let url = InstalledApps.shared.url(forName: name) else { return nil }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return url.deletingPathExtension().lastPathComponent
        }
    }

    private func activate(_ app: NSRunningApplication) {
        // Cooperative activation: ask the system to hand our activation right
        // to the target, then request the switch. Without the yield a menubar
        // app's activate() is frequently ignored on macOS 14+.
        NSApp.yieldActivation(to: app)
        app.activate(options: [.activateAllWindows])
    }

    func openURL(_ url: URL) -> Bool {
        clearActionTextState()
        return onMain {
            // LaunchServices hands a URL to any running copy of the browser,
            // which may be an automation profile. With only such copies,
            // start the user's own; with several, send it to the one the
            // user touched last (owner rule, 2026-09-28).
            if let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
               let bundleID = Bundle(url: handler)?.bundleIdentifier,
               AppCopies.onlyAutomation(bundleID: bundleID) {
                self.openNewCopy(at: handler, opening: [url])
                return true
            }
            if let copy = self.latestBrowserCopy(for: url),
               self.sendURL(url, to: copy) {
                self.activate(copy)
                return true
            }
            return NSWorkspace.shared.open(url)
        }
    }

    /// Starts a new copy of the app at `appURL` in front, opening `urls` in
    /// it. Without `createsNewApplicationInstance`, LaunchServices would hand
    /// the work to the running automation copy.
    private func openNewCopy(at appURL: URL, opening urls: [URL]) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        guard !urls.isEmpty else {
            NSWorkspace.shared.openApplication(
                at: appURL, configuration: configuration)
            return
        }
        NSWorkspace.shared.open(
            urls, withApplicationAt: appURL, configuration: configuration)
    }

    /// Seconds the results page gets, after `open_url`, to load and list a
    /// video; seconds the pressed video gets to become a watch page.
    private static let videoResultsTimeoutSeconds: TimeInterval = 10
    private static let videoWatchTimeoutSeconds: TimeInterval = 5
    private static let videoPollMs = 250

    /// The YouTube skill's press. `open_url` returns before the page loads,
    /// so poll the frontmost browser until its results page lists a video,
    /// then press it and wait for the watch page.
    func playFirstVideo(
        from resultsURL: URL, isCancelled: () -> Bool
    ) -> ActionVideoReceipt? {
        guard Permissions.accessibilityGranted else { return nil }

        let deadline = now() + Self.videoResultsTimeoutSeconds
        while now() < deadline, !isCancelled() {
            guard let app = onMain({ NSWorkspace.shared.frontmostApplication }),
                  let bundleID = app.bundleIdentifier,
                  ActionRuntimePolicy.isBrowserBundle(bundleID),
                  let result = ScreenContext.firstYouTubeResult(
                    of: app, resultsURL: resultsURL, isCancelled: isCancelled)
            else {
                sleep(ms: Self.videoPollMs)
                continue
            }

            // Last chance to stop before the press starts the video.
            guard !isCancelled() else { return nil }
            clearActionTextState()
            guard let watchURL = ScreenContext.playYouTubeResult(
                result, timeout: Self.videoWatchTimeoutSeconds,
                isCancelled: isCancelled)
            else { return nil }
            return ActionVideoReceipt(
                appName: app.localizedName ?? bundleID, bundleID: bundleID,
                watchURL: watchURL)
        }
        return nil
    }

    /// The last-used copy of the app that opens `url`, only when more than
    /// one copy runs; nil leaves the choice to LaunchServices.
    private func latestBrowserCopy(for url: URL) -> NSRunningApplication? {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
              let bundleID = Bundle(url: handler)?.bundleIdentifier
        else { return nil }
        let copies = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier == bundleID
        }
        guard copies.count > 1 else { return nil }
        return AppCopies.latest(bundleID: bundleID)
    }

    /// Hands `url` to one process with the standard get-URL Apple Event
    /// (the event LaunchServices itself sends). It needs the Automation
    /// consent page-aware dictation already asks for; without it, or when
    /// the browser does not accept the event, this returns false.
    private func sendURL(_ url: URL, to app: NSRunningApplication) -> Bool {
        let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
        let eventClass = AEEventClass(kInternetEventClass)
        let eventID = AEEventID(kAEGetURL)
        let permission = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, eventClass, eventID, false)
        guard permission == noErr else {
            veloraLog("Velora: action has no Automation consent for \(app.bundleIdentifier ?? "?") (\(permission)); LaunchServices picks the copy")
            return false
        }

        let event = NSAppleEventDescriptor(
            eventClass: eventClass, eventID: eventID,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(
            NSAppleEventDescriptor(string: url.absoluteString),
            forKeyword: AEKeyword(keyDirectObject))
        do {
            _ = try event.sendEvent(
                options: [.noReply], timeout: Self.urlEventTimeout)
            return true
        } catch {
            veloraLog("Velora: action could not hand the URL to pid \(app.processIdentifier): \(error)")
            return false
        }
    }

    func frontmostApp() -> (name: String, bundleID: String)? {
        onMain {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  let name = app.localizedName else { return nil }
            // Every time we notice an app, make sure its tree is being built.
            // Chromium/Electron expose nothing until asked, and enabling this
            // only when we launched the app meant a plan run against an
            // already-frontmost Slack never enabled it at all.
            self.enableAccessibility(for: app)
            return (name, app.bundleIdentifier ?? "")  // "" == unknown; never matched
        }
    }

    func foregroundWindow() -> ActionWindowIdentity? {
        onMain {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  let name = app.localizedName,
                  let bundleID = app.bundleIdentifier,
                  let rows = CGWindowListCopyWindowInfo(
                    [.optionOnScreenOnly, .excludeDesktopElements],
                    CGWindowID(kCGNullWindowID)) as? [[String: Any]],
                  let row = rows.first(where: {
                      ($0[kCGWindowOwnerPID as String] as? Int)
                          == Int(app.processIdentifier)
                          && ($0[kCGWindowLayer as String] as? Int) == 0
                  }),
                  let windowID = row[kCGWindowNumber as String] as? Int
            else { return nil }
            return ActionWindowIdentity(
                name: name, bundleID: bundleID,
                pid: Int(app.processIdentifier), windowID: windowID,
                processIdentity: CuaProcessIdentity.capture(
                    pid: app.processIdentifier))
        }
    }

    // MARK: - Accessibility reads

    /// Ask an Electron/Chromium app to build its accessibility tree. Idempotent
    /// per launch; the PID set is the cache.
    func enableAccessibility(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, !accessibilityEnabledPIDs.contains(pid),
              Permissions.accessibilityGranted else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        // Deliberately unchecked: the attribute reports "unsupported" on builds
        // where setting it works, so the only meaningful verification is
        // reading the tree afterwards (which the plan's own steps do).
        _ = AXUIElementSetAttributeValue(
            element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        accessibilityEnabledPIDs.insert(pid)
    }

    func frontmostWindowTitle() -> String? {
        if let browserPageOverride {
            return browserPageOverride(
                Self.mayAskForBrowserAutomation)?.title
        }
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier > 0 else { return nil }
        if BrowserPage.usesAppleScript(app.bundleIdentifier) {
            // Action observation must never open a new Automation permission
            // surface. Ordinary dictation primes this cache separately.
            return BrowserPage.cachedInfo(
                bundleID: app.bundleIdentifier)?.title
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID()
        else { return nil }
        let window = windowRef as! AXUIElement  // type-checked above
        // Messaging timeouts do not propagate to returned elements.
        AXUIElementSetMessagingTimeout(window, 0.5)
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                window, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What the focused field says about itself. A target-bound composer may
    /// expose the recipient in an authored label such as "Message Himesh".
    func focusedElementLabel() -> String? {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              let focused = ScreenContext.focusedElement(of: app) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.5)
        var parts: [String] = []
        // App-authored attributes ONLY. `kAXValue` is deliberately excluded: it
        // is the field's *contents*, which in this flow is the text the plan
        // itself just typed. Verifying against it would be circular — the plan
        // types "Priya" into a search box and then confirms it can see "Priya",
        // proving nothing about which conversation is open.
        for attribute in [kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
                          kAXTitleAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, attribute as CFString, &ref) == .success,
               let text = ref as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(String(text.prefix(200)))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The label of the ONE element the app says is active — a quick
    /// switcher's highlighted row.
    ///
    /// This deliberately reads a single element and never flattens a subtree.
    /// The previous version walked the results list and joined everything it
    /// found, which against real Slack produced "Suggestions … Here are some
    /// recent conversations: …" — a blob containing every recent contact. Any
    /// name in the list then satisfied a check meant to confirm one specific
    /// recipient, and a plan typed into the wrong window while reporting that
    /// it had verified the right one. A verification that matches too much is
    /// worse than no verification, because it manufactures confidence.
    ///
    /// Chromium maps `role=listbox`/`option` to AXList/AXStaticText, so
    /// `AXSelectedRows` never resolves on web content; what it does do is fold
    /// `aria-activedescendant` into the app's `AXFocusedUIElement`.
    func focusedSelectionLabel() -> String? {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier > 0 else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        guard let active = ScreenContext.axElement(
            appElement, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(active, 0.3)
        // The element's own words only. Its value is excluded for the same
        // reason as in `focusedElementLabel`: it is the text we just typed.
        var parts: [String] = []
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = ScreenContext.axString(active, attribute),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(String(text.prefix(160)))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// AX role of the focused element, for observations ("AXTextField" tells
    /// the model a search box is focused; "AXButton" tells it typing is lost).
    func focusedElementRole() -> String? {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication })
        else { return nil }
        return ScreenContext.focusedElementRole(of: app)
    }

    /// The labels visible in the frontmost window right now — what the model
    /// looks at between turns. Bounded walk; runs on the executor's queue.
    func visibleNames() -> [String] {
        guard let app = onMain({ NSWorkspace.shared.frontmostApplication })
        else { return [] }
        return ScreenContext.visibleNames(of: app)
    }

    func uiSnapshot() -> ActionUISnapshot? {
        guard let app = onMain({ NSWorkspace.shared.frontmostApplication })
        else {
            actionUISnapshot = nil
            findQuery = nil
            return nil
        }
        guard var snapshot = ScreenContext.actionUISnapshot(of: app) else {
            actionUISnapshot = nil
            if findQuery?.pid != app.processIdentifier { findQuery = nil }
            return nil
        }
        if let query = findQuery,
           query.pid != app.processIdentifier
            || !CFEqual(query.window, snapshot.focusedWindow) {
            findQuery = nil
        }
        // A complete full-window walk is returned as-is; only a partial one
        // is replaced by the sticky find-scoped walk.
        if let query = findQuery, !snapshot.observation.complete,
           let scoped = ScreenContext.findActionUISnapshot(
                scopedTo: snapshot, query: query.text) {
            snapshot = scoped
        }
        if let bundleID = app.bundleIdentifier,
           let bar = ActionMenuBarCache.shared.menuBar(
                pid: Int(app.processIdentifier), bundleID: bundleID) {
            snapshot = snapshot.replacingObservation(
                snapshot.observation.withMenuBar(bar))
        }
        actionUISnapshot = snapshot
        actionUISnapshotPID = app.processIdentifier
        return snapshot.observation
    }

    /// These come off the frontmost window, which is by definition what the
    /// user is looking at.
    var screenNamesAreUserVisible: Bool { true }

    /// Legacy label-addressed fallback. The frontmost app must still be the
    /// one the plan verified; the structured indexed path is preferred.
    func pressElement(label: String, expecting bundleID: String?) -> Bool {
        guard Permissions.accessibilityGranted else { return false }
        guard let app = onMain({ NSWorkspace.shared.frontmostApplication })
        else { return false }
        if let bundleID, !bundleID.isEmpty, app.bundleIdentifier != bundleID {
            return false
        }
        let pressed = ScreenContext.pressElement(labelled: label, in: app)
        if pressed { clearActionTextState() }
        return pressed
    }

    func pressElement(index: Int, snapshotID: String, label: String,
                      role: String, expecting bundleID: String?) -> Bool {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              snapshot.observation.id == snapshotID,
              let record = snapshot.observation.elements.first(where: {
                  $0.index == index
              }),
              record.role == role,
              !record.actions.contains(ActionUICapability.cuaClick),
              AppMatcher.normalize(record.label ?? "")
                == AppMatcher.normalize(label),
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.bundleIdentifier == snapshot.observation.bundleID,
              expectedBundle(bundleID, matches: snapshot.observation.bundleID)
        else { return false }
        let pressed = ScreenContext.pressActionElement(
            index: index, in: snapshot)
        // Any press can replace the tree or move focus. Never let a later
        // indexed step reuse capabilities from the old surface.
        actionUISnapshot = nil
        if pressed { clearActionTextState() }
        return pressed
    }

    func observedToggle(_ observed: ActionObservedToggle) -> Bool {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              snapshot.observation.id == observed.snapshotID,
              let record = snapshot.observation.elements.first(where: {
                  $0.index == observed.index
              }),
              AppMatcher.normalize(record.label ?? "")
                == AppMatcher.normalize(observed.label),
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier == actionUISnapshotPID,
              app.bundleIdentifier == snapshot.observation.bundleID
        else { return false }
        return ScreenContext.observedToggleState(
            index: observed.index, in: snapshot) == observed.state
    }

    func setElement(index: Int, snapshotID: String, label: String,
                    role: String, state: ActionUISetState,
                    expecting bundleID: String?) -> ActionUISetResult {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              snapshot.observation.complete,
              snapshot.observation.id == snapshotID,
              let record = snapshot.observation.elements.first(where: {
                  $0.index == index
              }),
              record.role == role, record.settable.contains(state),
              !record.actions.contains(ActionUICapability.cuaClick),
              AppMatcher.normalize(record.label ?? "")
                == AppMatcher.normalize(label),
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier == actionUISnapshotPID,
              app.bundleIdentifier == snapshot.observation.bundleID,
              expectedBundle(bundleID, matches: snapshot.observation.bundleID)
        else { return .stale }
        let result = ScreenContext.setActionElement(
            index: index, state: state, in: snapshot)
        // Like a press: the tree may have changed, so no later indexed step
        // reuses capabilities from it.
        actionUISnapshot = nil
        if result != .stale { clearActionTextState() }
        return result
    }

    func pressMenuItem(path: [String], snapshotID: String,
                       expecting bundleID: String?) -> Bool {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              snapshot.observation.id == snapshotID,
              let entry = snapshot.observation.menuBar?.entry(matching: path),
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier == actionUISnapshotPID,
              app.bundleIdentifier == snapshot.observation.bundleID,
              expectedBundle(bundleID, matches: snapshot.observation.bundleID)
        else { return false }
        let result = ScreenContext.pressMenuItem(
            path: entry, in: snapshot, binding: .focusedWindow)
        actionUISnapshot = nil
        ActionMenuBarCache.shared.invalidate(pid: Int(app.processIdentifier))
        if result == .failed {
            menuCommandFailure =
                "The menu command was not accepted. It was not retried."
        }
        guard result == .pressed else { return false }
        clearActionTextState()
        return true
    }

    func findUI(text: String, expecting bundleID: String?) -> Bool {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              let query = ActionFindPolicy.cleanedQuery(text),
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier == actionUISnapshotPID,
              app.bundleIdentifier == snapshot.observation.bundleID,
              expectedBundle(bundleID, matches: snapshot.observation.bundleID)
        else { return false }
        findQuery = FindQuery(
            text: query, pid: app.processIdentifier,
            window: snapshot.focusedWindow)
        return true
    }

    func verifyElement(index: Int, snapshotID: String, label: String,
                       role: String, target: String,
                       expecting bundleID: String?,
                       purpose: ActionVerificationPurpose) -> Bool {
        if purpose == .target { targetState.requireVerification() }
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.source == .native,
              snapshot.observation.id == snapshotID,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.bundleIdentifier == snapshot.observation.bundleID,
              expectedBundle(bundleID, matches: snapshot.observation.bundleID)
        else {
            if purpose == .target { targetState.clearTarget() }
            return false
        }
        guard ScreenContext.verifyActionElement(
            index: index, label: label, role: role, target: target,
            in: snapshot, purpose: purpose) else {
            if purpose == .target { targetState.clearTarget() }
            return false
        }
        guard purpose == .target else { return true }
        guard let pinned = Self.verifiedTextTarget(
            purpose: purpose, index: index, snapshot: snapshot,
            capture: { bundleID, element in
                ScreenContext.keystrokeStreamTarget(
                    bundleID: bundleID, element: element)
            }) else {
            targetState.clearTarget()
            return false
        }
        targetState.repin(pinned, owns: ScreenContext.keystrokeStreamOwnsDraft)
        return true
    }

    /// Converts target proof into one exact local typing capability. Goal
    /// proof deliberately has no path to this capture closure.
    static func verifiedTextTarget(
        purpose: ActionVerificationPurpose,
        index: Int,
        snapshot: ScreenActionUISnapshot,
        capture: (String, AXUIElement) -> ScreenKeystrokeStreamTarget?
    ) -> ScreenKeystrokeStreamTarget? {
        guard purpose == .target,
              let element = snapshot.elementsByIndex[index] else { return nil }
        return capture(snapshot.observation.bundleID, element)
    }

    /// URL of the frontmost page without opening a permission surface. AX
    /// browsers are read directly; Chromium uses context cached before Action.
    func frontmostPageURL() -> String? {
        if let browserPageOverride {
            return browserPageOverride(
                Self.mayAskForBrowserAutomation)?.url?.absoluteString
        }
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              ActionRuntimePolicy.isBrowserBundle(app.bundleIdentifier)
        else { return nil }
        if BrowserPage.usesAppleScript(app.bundleIdentifier) {
            return BrowserPage.cachedInfo(
                bundleID: app.bundleIdentifier)?.url?.absoluteString
        }
        return ScreenContext.pageURL(of: app, deep: true)?.absoluteString
    }

    // MARK: - Input

    /// Captures one proven editable AX field with a readable empty caret. A
    /// generic focused element is insufficient: a synthesized "e" on Gmail's
    /// document surface is an ambient keyboard shortcut, not text insertion.
    var hasFocusedTextTarget: Bool {
        guard Permissions.accessibilityGranted else {
            clearActionTextState()
            return false
        }
        if let target = targetState.target {
            guard ScreenContext.keystrokeStreamOwnsDraft(
                targetState.draft, target: target) else {
                clearActionTextState()
                return false
            }
            return true
        }
        guard targetState.mayCaptureGeneric,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier > 0,
              let target = ScreenContext.keystrokeStreamTarget(of: app),
              ScreenContext.keystrokeStreamOwnsDraft("", target: target)
        else {
            clearActionTextState()
            return false
        }
        targetState.captureGeneric(target)
        return true
    }

    var canPostInput: Bool {
        Permissions.accessibilityGranted
            && CGPreflightPostEventAccess()
            && !SecureInput.isActive
            && !screenIsLocked
    }

    /// Verified in the field: with the Mac locked, `loginwindow` is frontmost,
    /// no app can be activated, and a plan that ignored this would try to type
    /// its message at the login window.
    var screenIsLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    func typeText(_ text: String, expecting bundleID: String?) -> Bool {
        guard canPostInput, hasFocusedTextTarget,
              let target = targetState.target,
              expectedBundle(bundleID, matches: target.bundleID),
              ScreenContext.keystrokeStreamOwnsDraft(
                targetState.draft, target: target)
        else {
            clearActionTextState()
            return false
        }
        let priorDraft = targetState.draft
        let resultingDraft = priorDraft + text
        // Synchronous by design: the executor's next step (often Return) must
        // not race the characters into the field.
        let finished = DispatchSemaphore(value: 0)
        var succeeded = false
        inserter.insertViaTyping(
            text,
            targetBundleID: target.bundleID,
            targetElement: target.element,
            initialDeliveryCheck: {
                ScreenContext.keystrokeStreamOwnsDraft(priorDraft, target: target)
            },
            continuationDeliveryCheck: { [weak self] postedUTF16Units in
                guard let self,
                      let expectedDraft = ActionTypingProgress.expectedDraft(
                        priorDraft: priorDraft,
                        insertion: text,
                        postedUTF16Units: postedUTF16Units)
                else { return false }
                // The first check observes the unchanged starting caret. For
                // later chunks, briefly allow the target app's AX tree to
                // catch up with the event that was just posted.
                return self.actionDraftIsOwned(
                    expectedDraft,
                    target: target,
                    waitingUpTo: postedUTF16Units == 0 ? 0 : 0.2)
            },
            completion: { ok in
                succeeded = ok
                finished.signal()
            })
        let deadline = DispatchTime.now() + .milliseconds(max(3_000, text.count * 12))
        guard finished.wait(timeout: deadline) == .success, succeeded else {
            clearActionTextState()
            return false
        }

        // AX delivery is asynchronous relative to the posted CGEvent. Give the
        // app a short bounded window to expose the resulting caret and text,
        // then retain only a draft whose exact element and contents are proven.
        if actionDraftIsOwned(resultingDraft, target: target, waitingUpTo: 0.5) {
            targetState.updateDraft(resultingDraft)
            return true
        }
        clearActionTextState()
        return false
    }

    func pasteText(_ text: String, expecting bundleID: String?) -> Bool {
        // Single-line text keeps typing's zero-clipboard path; multi-line text
        // uses concealed multi-type NSPasteboard paste + Cmd+V so embedded
        // newlines never trigger premature Return/Send in chat composers.
        if !text.contains("\n") {
            return typeText(text, expecting: bundleID)
        }
        guard canPostInput, hasFocusedTextTarget,
              let target = targetState.target,
              expectedBundle(bundleID, matches: target.bundleID),
              ScreenContext.keystrokeStreamOwnsDraft(
                targetState.draft, target: target),
              let vKeyCode = ActionKey.keyCode(for: "v")
        else {
            clearActionTextState()
            return false
        }
        let priorDraft = targetState.draft
        let resultingDraft = priorDraft + text
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = onMain {
            let pb = NSPasteboard.general
            let items = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in
                    item.data(forType: type).map { (type, $0) }
                }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            pb.setData(Data(), forType: concealedType)
            OwnPasteboardWrites.note(pb)
            return items
        }
        let changeCountAfterWrite: Int = onMain { NSPasteboard.general.changeCount }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: false)
        else {
            restorePasteboard(saved, expectedChangeCount: changeCountAfterWrite)
            clearActionTextState()
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        let landed = actionDraftIsOwned(resultingDraft, target: target, waitingUpTo: 0.6)
        restorePasteboard(saved, expectedChangeCount: changeCountAfterWrite)
        if landed {
            targetState.updateDraft(resultingDraft)
            return true
        }
        clearActionTextState()
        return false
    }

    private func restorePasteboard(
        _ saved: [[(NSPasteboard.PasteboardType, Data)]],
        expectedChangeCount: Int
    ) {
        onMain {
            let pb = NSPasteboard.general
            // Never clobber something the user copied during the paste window.
            guard pb.changeCount == expectedChangeCount else { return }
            // Putting the old clipboard back is not a fresh copy.
            defer { OwnPasteboardWrites.note(pb) }
            pb.clearContents()
            guard !saved.isEmpty else { return }
            let items: [NSPasteboardItem] = saved.map { pairs in
                let item = NSPasteboardItem()
                for (type, data) in pairs {
                    item.setData(data, forType: type)
                }
                return item
            }
            pb.writeObjects(items)
        }
    }

    func pressKey(name: String, mods: [String], keyCode: CGKeyCode,
                  flags: CGEventFlags, expecting bundleID: String?) -> Bool {
        // One definition of "commits text", shared with the background host:
        // the policy table, judged on the plan's own key name. The old
        // keycode inference agreed only by coincidence (review finding).
        let committing = ActionPlan.Limits.committingKeys.contains(name.lowercased())
        if committing {
            guard let target = targetState.target,
                  !targetState.draft.isEmpty,
                  expectedBundle(bundleID, matches: target.bundleID),
                  ScreenContext.keystrokeStreamOwnsDraft(
                    targetState.draft, target: target)
            else {
                clearActionTextState()
                return false
            }
        }
        guard canPostInput else {
            if committing { clearActionTextState() }
            return false
        }
        if let bundleID, !bundleID.isEmpty,
           onMain({ NSWorkspace.shared.frontmostApplication?.bundleIdentifier }) != bundleID {
            if committing { clearActionTextState() }
            return false
        }
        let pressed = inserter.pressKey(keyCode, flags: flags)
        if pressed { clearActionTextState() }
        return pressed
    }

    func sleep(ms: Int) {
        guard ms > 0 else { return }
        Thread.sleep(forTimeInterval: Double(ms) / 1000)
    }

    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}
