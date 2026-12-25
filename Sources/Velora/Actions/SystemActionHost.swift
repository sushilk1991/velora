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

/// The field this action is typing into, and what it has typed there so far.
struct ActionTextTargetState {
    private(set) var target: ScreenKeystrokeStreamTarget?
    private(set) var draft = ""

    mutating func capture(_ target: ScreenKeystrokeStreamTarget) {
        self.target = target
        draft = ""
    }

    mutating func updateDraft(_ draft: String) { self.draft = draft }

    mutating func clear() {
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
///   wait rather than an assumption. `yieldActivation` is what makes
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
    /// Sticky `find` query, bound to the exact process and AX window it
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

    func beginActionInputSession(command _: String) { reset() }
    func endActionInputSession() { reset() }

    private func reset() {
        targetState.clear()
        actionUISnapshot = nil
        findQuery = nil
        menuCommandFailure = nil
    }

    private func clearActionTextState() {
        targetState.clear()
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
                  ActionBrowsers.contains(bundleID),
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

    func actionWindow() -> ActionWindowIdentity? {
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

    /// AX role of the focused element, for observations ("AXTextField" tells
    /// the model a search box is focused; "AXButton" tells it typing is lost).
    func focusedElementRole() -> String? {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication })
        else { return nil }
        return ScreenContext.focusedElementRole(of: app)
    }

    func focusedText() -> String? {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              let focused = ScreenContext.focusedElement(of: app) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.5)
        return ScreenContext.axString(focused, kAXValueAttribute)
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

    /// The snapshot `snapshotID` names, while it still describes the window in
    /// front.
    private func current(_ snapshotID: String) -> ScreenActionUISnapshot? {
        guard Permissions.accessibilityGranted,
              let snapshot = actionUISnapshot,
              snapshot.observation.id == snapshotID,
              onMain({ NSWorkspace.shared.frontmostApplication })?.processIdentifier
                == actionUISnapshotPID
        else { return nil }
        return snapshot
    }

    func pressElement(_ element: ActionUIElement, snapshotID: String) -> ActionPressResult {
        guard let snapshot = current(snapshotID) else { return .stale }
        // Any press can replace the tree or move focus, so nothing listed
        // before it may be used after it.
        actionUISnapshot = nil
        let result = ScreenContext.pressActionElement(index: element.index, in: snapshot)
        if result != .stale { clearActionTextState() }
        return result
    }

    func setElement(_ element: ActionUIElement, snapshotID: String,
                    state: ActionUISetState) -> ActionUISetResult {
        guard let snapshot = current(snapshotID) else { return .stale }
        actionUISnapshot = nil
        let result = ScreenContext.setActionElement(
            index: element.index, state: state, in: snapshot)
        if result != .stale { clearActionTextState() }
        return result
    }

    func pressMenuItem(path: [String], snapshotID: String) -> ActionPressResult {
        guard let snapshot = current(snapshotID),
              let entry = snapshot.observation.menuBar?.entry(matching: path)
        else { return .stale }
        actionUISnapshot = nil
        let result = ScreenContext.pressMenuItem(
            path: entry, in: snapshot, binding: .focusedWindow)
        ActionMenuBarCache.shared.invalidate(pid: Int(actionUISnapshotPID))
        switch result {
        case .pressed:
            clearActionTextState()
            return .pressed
        case .refused:
            return .stale
        case .failed:
            menuCommandFailure =
                "The menu command was not accepted. It was not retried."
            return .failed
        }
    }

    func findUI(text: String) -> Bool {
        guard let snapshot = actionUISnapshot, current(snapshot.observation.id) != nil,
              let query = ActionFindPolicy.cleanedQuery(text) else { return false }
        findQuery = FindQuery(
            text: query, pid: actionUISnapshotPID, window: snapshot.focusedWindow)
        return true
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
              ActionBrowsers.contains(app.bundleIdentifier)
        else { return nil }
        if BrowserPage.usesAppleScript(app.bundleIdentifier) {
            return BrowserPage.cachedInfo(
                bundleID: app.bundleIdentifier)?.url?.absoluteString
        }
        return ScreenContext.pageURL(of: app, deep: true)?.absoluteString
    }

    // MARK: - Input

    /// The field that has the keyboard, when it is really one: a synthesized
    /// "e" on Gmail's page surface is a shortcut, not text.
    ///
    /// Most fields also show their caret, and typing into those is checked
    /// character by character. Some (custom editors, terminals) do not, and
    /// are typed into as they are.
    var hasFocusedTextTarget: Bool {
        guard Permissions.accessibilityGranted,
              let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              app.processIdentifier > 0 else {
            clearActionTextState()
            return false
        }
        if let target = targetState.target,
           ScreenContext.keystrokeStreamOwnsDraft(targetState.draft, target: target) {
            return true
        }
        clearActionTextState()
        if let target = ScreenContext.keystrokeStreamTarget(of: app),
           ScreenContext.keystrokeStreamOwnsDraft("", target: target) {
            targetState.capture(target)
            return true
        }
        return ActionSafetyGate.isEditable(ScreenContext.focusedElementRole(of: app) ?? "")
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

    /// Longer text, and any with a line break, is pasted: Return typed into a
    /// chat would send half a message.
    private static let pasteFrom = 200

    func typeText(_ text: String, expecting bundleID: String?) -> Bool {
        guard canPostInput, hasFocusedTextTarget else {
            clearActionTextState()
            return false
        }
        if let target = targetState.target, !expectedBundle(bundleID, matches: target.bundleID) {
            clearActionTextState()
            return false
        }
        if text.contains("\n") || text.count >= Self.pasteFrom {
            return paste(text)
        }
        guard let target = targetState.target else { return typeUnread(text, expecting: bundleID) }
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

    /// Types into a field that does not show its caret. The app and the
    /// focused element are checked before every chunk; what arrived is not.
    private func typeUnread(_ text: String, expecting bundleID: String?) -> Bool {
        guard let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              let front = app.bundleIdentifier, expectedBundle(bundleID, matches: front),
              let element = ScreenContext.focusedElement(of: app) else { return false }
        let finished = DispatchSemaphore(value: 0)
        var succeeded = false
        inserter.insertViaTyping(text, targetBundleID: front, targetElement: element) { ok in
            succeeded = ok
            finished.signal()
        }
        return finished.wait(timeout: .now() + .milliseconds(max(3_000, text.count * 12))) == .success
            && succeeded
    }

    private func paste(_ text: String) -> Bool {
        guard let vKeyCode = ActionKey.keyCode(for: "v") else { return false }
        let target = targetState.target
        let resultingDraft = targetState.draft + text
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
        let landed: Bool
        if let target {
            landed = actionDraftIsOwned(resultingDraft, target: target, waitingUpTo: 0.6)
        } else {
            // No caret to read. Give the app time to take the clipboard.
            sleep(ms: 400)
            landed = true
        }
        restorePasteboard(saved, expectedChangeCount: changeCountAfterWrite)
        if landed, target != nil {
            targetState.updateDraft(resultingDraft)
            return true
        }
        clearActionTextState()
        return landed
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

    func pressKey(name: String, mods: [String], expecting bundleID: String?) -> Bool {
        guard canPostInput, let code = ActionKey.keyCode(for: name),
              let front = onMain({ NSWorkspace.shared.frontmostApplication?.bundleIdentifier }),
              expectedBundle(bundleID, matches: front) else { return false }
        clearActionTextState()
        return inserter.pressKey(code, flags: ActionModifier.flags(for: mods))
    }

    // MARK: - Native tools

    func mediaControl(_ state: ActionMediaState) -> ActionMediaControlResult {
        guard let app = onMain({ NSWorkspace.shared.frontmostApplication }),
              let name = app.localizedName, let bundleID = app.bundleIdentifier
        else { return .unavailable }
        return NativeMediaAutomation.shared.perform(
            state,
            target: ActionProcessIdentity(
                name: name, bundleID: bundleID, pid: Int(app.processIdentifier),
                processIdentity: CuaProcessIdentity.capture(pid: app.processIdentifier)),
            maySend: { true })
    }

    func runTool(_ step: ActionStep, isCancelled: @escaping () -> Bool) -> ActionToolResult {
        NativeTools.run(step, shellAccess: shellAccessEnabled, isCancelled: isCancelled)
    }

    func sleep(ms: Int) {
        guard ms > 0 else { return }
        Thread.sleep(forTimeInterval: Double(ms) / 1000)
    }

    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}
