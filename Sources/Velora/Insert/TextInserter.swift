import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

extension Notification.Name {
    /// Text was pasted by a surface that does not share the dictation
    /// controller's inserter (currently History's "Insert again").
    static let veloraExternalTextInsertion = Notification.Name("VeloraExternalTextInsertion")
}

/// Inserts dictated text into the frontmost app.
///
/// Default strategy: the controller persistently stages the final transcript,
/// then this inserter snapshots it, sets any boundary-adjusted delivery text,
/// synthesizes ⌘V, and restores the staged transcript after 800 ms.
/// Fallback strategy: CGEvent unicode typing (chunked ≤ 20 UTF-16 units per
/// event) for apps that block programmatic paste — used automatically for
/// terminal-like apps (`AppConfig.typingFallbackApps`).
///
/// Posting CGEvents requires the Accessibility TCC grant; without it the post
/// is a silent no-op (see spikes/menubar/FINDINGS.md).
final class TextInserter {
    struct TypingOutcome: Equatable {
        let completed: Bool
        /// UTF-16 units included in events already posted to the target. A
        /// non-zero failed delivery may have changed user text and must never
        /// be treated as though live typing was unavailable.
        let postedUTF16Units: Int
    }

    struct KeystrokeRevisionOutcome: Equatable {
        let completed: Bool
        let postedDeleteCount: Int
        let postedUTF16Units: Int

        var postedAnyEvent: Bool {
            postedDeleteCount > 0 || postedUTF16Units > 0
        }
    }

    /// Delay before restoring the user's pasteboard (docs/SPEC.md). Long
    /// enough for the target app to service the synthetic ⌘V; restore is
    /// additionally guarded by a `changeCount` check so a late paste (or a
    /// user copy in the window) is never clobbered.
    /// How long the dictated text stays on the pasteboard before the user's
    /// original clipboard is restored. Heavy Electron apps can service the
    /// synthetic ⌘V after 300 ms — they'd paste the RESTORED clipboard instead
    /// of the transcript (review finding). 800 ms is still well under a human
    /// copy-paste cycle, and the changeCount guard protects user copies.
    private static let restoreDelay: TimeInterval = 0.8
    /// CGEvent unicode string limit per event.
    private static let typingChunk = 20

    /// Clipboard-manager conventions (http://nspasteboard.org): transient
    /// content should be ignored, concealed content never displayed/stored.
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: NSPasteboard
    private var stagedPreviousClipboard: [NSPasteboardItem]?
    private var stagedChangeCount: Int?
    private let pasteDeliveryOverride: ((String?, AXUIElement?) -> Bool)?
    private let pasteCommandOverride: (() -> Bool)?
    private let copyCommandOverride: (() -> Bool)?

    init(
        pasteboard: NSPasteboard = .general,
        pasteDeliveryOverride: ((String?, AXUIElement?) -> Bool)? = nil,
        pasteCommandOverride: (() -> Bool)? = nil,
        copyCommandOverride: (() -> Bool)? = nil
    ) {
        self.pasteboard = pasteboard
        self.pasteDeliveryOverride = pasteDeliveryOverride
        self.pasteCommandOverride = pasteCommandOverride
        self.copyCommandOverride = copyCommandOverride
    }

    // MARK: - Continuation boundary (targets with no readable AX caret)

    /// What the last successful delivery wrote, and where. Many Electron/web
    /// targets expose no caret over AX, so `selectionBoundary` returns nil and
    /// an immediately following dictation would glue onto this text with no
    /// separator. The tail stands in for the text before the caret.
    struct PriorDelivery {
        let bundleID: String
        let element: AXUIElement?
        let tail: String
        let at: Date
    }

    private var priorDelivery: PriorDelivery?
    /// The last paste's deferred clipboard restore, so a selection capture
    /// that starts inside `restoreDelay` can settle it first.
    private var pendingRestore: (
        saved: [NSPasteboardItem], changeCount: Int, work: DispatchWorkItem)?
    /// Follow-up dictations this close together into the same target count as
    /// a continuation of the prior text. Bounded and short: past it, the caret
    /// has too often moved (message sent, click elsewhere) for the memory to
    /// be trusted.
    static let continuationWindow: TimeInterval = 15

    /// Synthesizes the boundary for a delivery whose AX caret read failed: the
    /// prior delivery's tail runs through the normal `TextInsertionBoundary`
    /// rules, so a follow-up sentence gets its one separating space while a
    /// punctuation-only follow-up stays attached. Applies only to the same
    /// non-code target within `continuationWindow`; Code/Terminal modes and
    /// typing-fallback (terminal-like) apps never get invented separators.
    static func continuationBoundary(
        prior: PriorDelivery?,
        targetBundleID: String?,
        targetElement: AXUIElement?,
        mode: String?,
        typingFallbackApps: Set<String>,
        now: Date = Date()
    ) -> TextSelectionBoundary? {
        guard let prior, let targetBundleID,
              prior.bundleID == targetBundleID,
              now.timeIntervalSince(prior.at) >= 0,
              now.timeIntervalSince(prior.at) <= continuationWindow,
              !isCodeLike(mode: mode),
              !typingFallbackApps.contains(targetBundleID)
        else { return nil }
        // A readable focused element that differs from the recorded one means
        // the user moved fields — the prior text is not adjacent to this
        // caret. When either side is unreadable, bundle + window is the only
        // signal we have.
        if let recorded = prior.element, let targetElement,
           !CFEqual(recorded, targetElement) {
            return nil
        }
        return TextSelectionBoundary(before: prior.tail, after: "")
    }

    /// Mirrors `TextInsertionBoundary`'s Code/Terminal mode test: dictated
    /// code assembles tokens, so a separator must never be invented for it.
    private static func isCodeLike(mode: String?) -> Bool {
        guard let mode = mode?.lowercased() else { return false }
        return mode == "code" || mode == "terminal"
    }

    /// Remembers a successful delivery for `continuationBoundary`. The used
    /// boundary's `before` context is chained in so a punctuation-only
    /// follow-up ("!") doesn't erase the sentence it attached to.
    private func recordDelivery(
        _ deliveryText: String, precededBy before: String?,
        targetBundleID: String?, targetElement: AXUIElement?
    ) {
        guard let targetBundleID else {
            priorDelivery = nil
            return
        }
        let tail = String(
            ((before ?? "") + deliveryText).suffix(TextSelectionBoundary.contextLimit))
        priorDelivery = PriorDelivery(
            bundleID: targetBundleID, element: targetElement, tail: tail, at: Date())
    }

    /// Forgets the prior delivery — called when the caret demonstrably moved
    /// (Return pressed, insertion undone, selection edited) so a stale tail
    /// can't invent a separator.
    func resetContinuationContext() {
        priorDelivery = nil
    }

    /// Puts a history record's text back on the clipboard and pastes it into
    /// the app it came from (best effort — needs Accessibility, degrades to a
    /// plain copy). Shared by the History tab and the HUD context menu.
    static func insertAgain(_ record: DictationRecord) {
        guard !record.final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NotificationCenter.default.post(name: .veloraExternalTextInsertion, object: nil)
        let inserter = TextInserter()
        inserter.copyToClipboard(record.final)
        guard let bundleID = record.targetBundleID,
              let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleID).first
        else { return }
        app.activate(options: [.activateAllWindows])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            inserter.insert(record.final, targetBundleID: bundleID, mode: record.mode)
        }
    }

    /// Inserts `text` into the app identified by `bundleID`, choosing the
    /// strategy from per-app configuration. Every attempt is logged so
    /// `log show --predicate 'process == "Velora"'` tells the whole story.
    func insert(
        _ text: String,
        targetBundleID: String?,
        mode: String? = nil,
        expectedTargetElement: AXUIElement? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard Self.deliveryAllowed(
            targetBundleID: targetBundleID,
            targetElement: expectedTargetElement
        ) else {
            NSLog("Velora: insertion aborted before boundary read — target is not safe")
            completion?(false)
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let targetStillFocused = targetBundleID == nil || frontmost?.bundleIdentifier == targetBundleID
        let currentTargetElement = targetStillFocused
            ? ScreenContext.focusedElement(of: frontmost)
            : nil
        guard Self.expectedTargetMatches(
            expectedTargetElement,
            current: currentTargetElement
        ) else {
            NSLog("Velora: insertion aborted — original target field changed")
            completion?(false)
            return
        }
        let targetElement = expectedTargetElement ?? currentTargetElement
        // When the target exposes no AX caret, fall back to the memory of what
        // we just delivered there so consecutive dictations don't concatenate.
        let boundary = targetElement.flatMap { ScreenContext.selectionBoundary(of: $0) }
            ?? Self.continuationBoundary(
                prior: priorDelivery, targetBundleID: targetBundleID,
                targetElement: targetElement, mode: mode,
                typingFallbackApps: Set(AppConfig.shared.typingFallbackApps))
        let deliveryText = TextInsertionBoundary.adjusted(
            text, boundary: boundary, mode: mode)

        // AX boundary reads are IPC and can take long enough for focus or
        // secure-input state to change. Revalidate after them, immediately
        // before choosing a delivery path.
        guard Self.deliveryAllowed(
            targetBundleID: targetBundleID, targetElement: targetElement
        ) else {
            NSLog("Velora: insertion aborted after boundary read — target no longer safe")
            completion?(false)
            return
        }
        if let bundleID = targetBundleID,
           AppConfig.shared.typingFallbackApps.contains(bundleID) {
            NSLog(
                "Velora: insert method=type target=%@ trusted=%@ chars=%ld",
                bundleID, Permissions.accessibilityGranted ? "yes" : "no", deliveryText.count)
            insertViaTyping(
                deliveryText,
                targetBundleID: targetBundleID,
                targetElement: targetElement,
                completion: { [weak self] inserted in
                if inserted {
                    self?.recordDelivery(
                        deliveryText, precededBy: boundary?.before,
                        targetBundleID: targetBundleID, targetElement: targetElement)
                }
                completion?(inserted)
            })
        } else {
            let inserted = insertViaPasteboard(
                deliveryText,
                targetBundleID: targetBundleID,
                targetElement: targetElement)
            if inserted {
                recordDelivery(
                    deliveryText, precededBy: boundary?.before,
                    targetBundleID: targetBundleID, targetElement: targetElement)
            }
            completion?(inserted)
        }
    }

    /// True when the process can post keyboard events (Accessibility granted).
    static var canPostEvents: Bool {
        CGPreflightPostEventAccess()
    }

    // MARK: - Own-window insertion (no TCC)

    /// Inserts `text` into the first responder of Velora's own key window via
    /// the responder chain — used when Velora itself is frontmost (the
    /// onboarding try-it TextEditor). This is our own process, so it needs
    /// ZERO Accessibility/TCC (exactly right for first-run, before the user
    /// has granted anything, and it dodges the "focus changed" clipboard
    /// diversion that fires because the context tracker ignores Velora's own
    /// activations). Returns false when there is no text responder to receive
    /// the insertion, so the caller can fall back.
    @discardableResult
    func insertIntoOwnWindow(_ text: String, mode: String? = nil) -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else {
            NSLog("Velora: own-window insert — no key window / first responder")
            return false
        }
        return Self.insert(text, mode: mode, into: responder)
    }

    /// Inserts `text` at one responder of Velora's own window. Returns false
    /// when the responder is not a text target.
    static func insert(_ text: String, mode: String?, into responder: NSResponder) -> Bool {
        // SwiftUI TextEditor / NSTextField field editors are backed by an
        // NSTextView; insertText(_:replacementRange:) respects the selection.
        if let textView = responder as? NSTextView {
            // A read-only view drops the words but insertText still returns.
            guard textView.isEditable else {
                NSLog("Velora: own-window insert — text view is read-only")
                return false
            }

            let selectedRange = textView.selectedRange()
            let boundary = TextSelectionBoundary(text: textView.string, utf16Range: selectedRange)
            let deliveryText = TextInsertionBoundary.adjusted(
                text, boundary: boundary, mode: mode)
            textView.insertText(deliveryText, replacementRange: selectedRange)
            NSLog("Velora: own-window insert via NSTextView chars=%ld", deliveryText.count)
            return true
        }
        // Any other text input client. Not "responds to insertText:": every
        // NSResponder does, a window included, and passes it up the chain
        // into nothing, so Home's Start Dictation reported words that
        // landed nowhere.
        if let client = responder as? NSTextInputClient {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            NSLog("Velora: own-window insert via text input client chars=%ld", text.count)
            return true
        }
        NSLog("Velora: own-window insert — first responder is not a text target")
        return false
    }

    // MARK: - Pasteboard + ⌘V

    /// Makes a final result persistently available for manual paste before any
    /// best-effort insertion is attempted. The synthesized Command-V path then
    /// snapshots this item and restores the final transcript, not the user's
    /// older clipboard contents.
    func stageFinalOutput(_ text: String, restoringPreviousClipboard: Bool = false) {
        settlePendingRestore()
        stagedPreviousClipboard = restoringPreviousClipboard ? Self.snapshotItems(from: pasteboard) : nil
        let changeCount = writeDictation(text, to: pasteboard)
        stagedChangeCount = changeCount
        NSLog(
            "Velora: staged final output chars=%ld changeCount=%ld",
            text.count, changeCount)
    }

    /// Compatibility name used by history/file-transcription actions that put
    /// text on the clipboard without attempting insertion.
    func copyToClipboard(_ text: String) {
        stageFinalOutput(text)
    }

    /// Writes the dictated text as a transient + concealed string item so
    /// clipboard managers skip it. Returns the pasteboard `changeCount` after
    /// our write.
    @discardableResult
    private func writeDictation(_ text: String, to pasteboard: NSPasteboard) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: Self.transientType)
        pasteboard.setString("", forType: Self.concealedType)
        OwnPasteboardWrites.note(pasteboard)
        return pasteboard.changeCount
    }

    @discardableResult
    func insertViaPasteboard(
        _ text: String,
        targetBundleID: String? = nil,
        targetElement: AXUIElement? = nil,
        /// Optional caller-owned invariant checked both before touching the
        /// pasteboard and again immediately before Command-V. Voice Edit uses
        /// this for exact text + range identity, closing the window in which a
        /// selection can move inside the same focused element.
        additionalDeliveryCheck: (() -> Bool)? = nil
    ) -> Bool {
        guard pasteDeliveryAllowed(
            targetBundleID: targetBundleID, targetElement: targetElement),
            additionalDeliveryCheck?() ?? true
        else {
            NSLog("Velora: paste aborted — target no longer safe")
            return false
        }
        let pasteboard = self.pasteboard
        let changeCountBefore = pasteboard.changeCount

        let saved = Self.snapshotItems(from: pasteboard)

        let ourChangeCount = writeDictation(text, to: pasteboard)
        NSLog(
            "Velora: insert method=paste target=%@ trusted=%@ changeCount %ld→%ld",
            targetBundleID ?? "unknown",
            Permissions.accessibilityGranted ? "yes" : "no",
            changeCountBefore, ourChangeCount)

        // Recheck once more after the pasteboard write. If focus moved in this
        // tiny window — or Voice Edit's exact range identity changed — restore
        // the staged/saved clipboard and post no event.
        guard pasteDeliveryAllowed(
                  targetBundleID: targetBundleID, targetElement: targetElement),
              additionalDeliveryCheck?() ?? true,
              postCommandV()
        else {
            _ = Self.restore(saved, to: pasteboard, ifUnchanged: ourChangeCount)
            NSLog("Velora: paste aborted before Command-V — clipboard restored")
            return false
        }

        let restoreItems = stagedChangeCount == changeCountBefore
            ? (stagedPreviousClipboard ?? saved) : saved
        stagedPreviousClipboard = nil
        stagedChangeCount = nil
        let work = DispatchWorkItem { [weak self] in
            // Only restore if the pasteboard still holds our write. If the
            // user (or anything else) wrote to it during the window, restoring
            // would clobber their copy — skip entirely.
            _ = Self.restore(restoreItems, to: pasteboard, ifUnchanged: ourChangeCount)
            if self?.pendingRestore?.changeCount == ourChangeCount {
                self?.pendingRestore = nil
            }
        }
        pendingRestore = (saved: restoreItems, changeCount: ourChangeCount, work: work)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.restoreDelay, execute: work)
        return true
    }

    /// Own-window and Unicode typing do not use the paste helper's restore.
    /// A failed delivery never calls this, leaving the result available to paste.
    func restoreClipboardAfterSuccessfulDelivery() {
        guard let saved = stagedPreviousClipboard, let count = stagedChangeCount else { return }
        stagedPreviousClipboard = nil
        stagedChangeCount = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = Self.restore(saved, to: self.pasteboard, ifUnchanged: count)
            if self.pendingRestore?.changeCount == count { self.pendingRestore = nil }
        }
        pendingRestore = (saved: saved, changeCount: count, work: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay, execute: work)
    }

    /// Runs the last paste's deferred restore now, if it is still waiting.
    /// A selection capture that starts inside the restore window would
    /// otherwise snapshot the staged dictation as the user's clipboard, and
    /// the restore firing mid-poll would pass for the app's copy.
    private func settlePendingRestore() {
        guard let pending = pendingRestore else { return }
        pendingRestore = nil
        pending.work.cancel()
        _ = Self.restore(
            pending.saved, to: pasteboard, ifUnchanged: pending.changeCount)
    }

    /// Copies all pasteboard items and representations. Kept internal so the
    /// preservation contract can be tested with an isolated named pasteboard.
    static func snapshotItems(from pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    /// Restores only if the pasteboard still contains Velora's temporary
    /// write. A user copy during the paste window always wins.
    @discardableResult
    static func restore(
        _ items: [NSPasteboardItem], to pasteboard: NSPasteboard,
        ifUnchanged expectedChangeCount: Int
    ) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
        OwnPasteboardWrites.note(pasteboard)
        return true
    }

    private func postCommandV() -> Bool {
        if let pasteCommandOverride { return pasteCommandOverride() }
        return pressKey(Hotkey.keyCode(for: "v") ?? 9, flags: .maskCommand)
    }

    // MARK: - Selection capture via ⌘C

    /// How long the target app gets to service a synthetic ⌘C before Velora
    /// concludes nothing was selected. Chrome copies in well under 100 ms;
    /// a loaded Electron app needs more.
    private static let copySettleSeconds: TimeInterval = 0.5

    /// Reads the frontmost app's selection by asking the app itself to copy
    /// it. This is the path for apps whose Accessibility tree exposes no
    /// selection at all — Chrome, for any selection on a web page.
    ///
    ///   snapshot clipboard → ⌘C → wait for changeCount to move
    ///        → read string → put the user's clipboard back → completion
    ///
    /// Nil when the app copies nothing (an app with no selection ignores ⌘C,
    /// so the pasteboard never changes) or copies only whitespace. The wait
    /// is asynchronous for the same reason `ScreenContext.settle` is: the
    /// hotkey tap lives on the main run loop.
    func captureSelectionViaClipboard(
        completion: @escaping (String?) -> Void
    ) {
        let pasteboard = self.pasteboard
        settlePendingRestore()
        let saved = Self.snapshotItems(from: pasteboard)
        let changeCountBefore = pasteboard.changeCount
        guard postCommandC() else {
            completion(nil)
            return
        }
        // An app declares its types before the string lands, so a moved
        // change count alone can read as nil mid-write.
        ScreenContext.settle(
            until: {
                pasteboard.changeCount != changeCountBefore
                    && pasteboard.string(forType: .string) != nil
            },
            seconds: Self.copySettleSeconds
        ) { copied in
            let text = copied ? pasteboard.string(forType: .string) : nil
            if pasteboard.changeCount != changeCountBefore {
                _ = Self.restore(saved, to: pasteboard, ifUnchanged: pasteboard.changeCount)
            }
            guard let text else {
                NSLog("Velora: clipboard capture — app copied nothing")
                completion(nil)
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            NSLog("Velora: clipboard capture — %ld chars", text.count)
            completion(trimmed.isEmpty ? nil : text)
        }
    }

    private func postCommandC() -> Bool {
        if let copyCommandOverride { return copyCommandOverride() }
        return pressKey(Hotkey.keyCode(for: "c") ?? 8, flags: .maskCommand)
    }

    private func pasteDeliveryAllowed(
        targetBundleID: String?, targetElement: AXUIElement?
    ) -> Bool {
        if let pasteDeliveryOverride {
            return pasteDeliveryOverride(targetBundleID, targetElement)
        }
        return Self.deliveryAllowed(
            targetBundleID: targetBundleID, targetElement: targetElement)
    }

    /// Posts one key press (down+up) with the given modifiers. Keycodes are
    /// positional, so callers sending character shortcuts resolve them through
    /// `Hotkey.keyCode(for:)` first. Modified CGEvents deliberately carry no
    /// Unicode payload; macOS 26 can treat those as text input and silently
    /// discard the shortcut.
    @discardableResult
    func pressKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    // MARK: - Unicode typing fallback

    /// Types `text` as synthesized unicode key events. Layout-independent,
    /// handles emoji; paced at 2 ms per chunk so target apps keep up.
    func insertViaTyping(
        _ text: String,
        targetBundleID: String? = nil,
        targetElement: AXUIElement? = nil,
        initialDeliveryCheck: (() -> Bool)? = nil,
        continuationDeliveryCheck: ((Int) -> Bool)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        insertViaTypingDetailed(
            text,
            targetBundleID: targetBundleID,
            targetElement: targetElement,
            initialDeliveryCheck: initialDeliveryCheck,
            continuationDeliveryCheck: continuationDeliveryCheck
        ) { outcome in
            completion?(outcome.completed)
        }
    }

    /// Source-compatible adapter for Stream Typing's input-generation guard.
    /// Action Mode uses the progress-aware overload above; Stream does not
    /// derive AX draft ownership from the posted prefix here.
    func insertViaTyping(
        _ text: String,
        targetBundleID: String? = nil,
        targetElement: AXUIElement? = nil,
        initialDeliveryCheck: (() -> Bool)? = nil,
        continuationDeliveryCheck: @escaping () -> Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        let progressCheck: (Int) -> Bool = { _ in continuationDeliveryCheck() }
        insertViaTyping(
            text,
            targetBundleID: targetBundleID,
            targetElement: targetElement,
            initialDeliveryCheck: initialDeliveryCheck,
            continuationDeliveryCheck: progressCheck,
            completion: completion)
    }

    /// Detailed variant used by Stream Typing, where "nothing was posted"
    /// and "a prefix may have been posted" require different safe fallbacks.
    func insertViaTypingDetailed(
        _ text: String,
        targetBundleID: String? = nil,
        targetElement: AXUIElement? = nil,
        initialDeliveryCheck: (() -> Bool)? = nil,
        continuationDeliveryCheck: ((Int) -> Bool)? = nil,
        completion: @escaping (TypingOutcome) -> Void
    ) {
        // Typing is slow for long strings; keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            // Split so the log names WHICH gate refused: "the target moved" and
            // "the caller's own precondition failed" need different fixes, and
            // a single combined guard made both invisible.
            guard Self.deliveryAllowed(
                targetBundleID: targetBundleID, targetElement: targetElement)
            else {
                NSLog("Velora: typing refused before the first key — "
                      + "target not deliverable (%@)", targetBundleID ?? "any app")
                DispatchQueue.main.async {
                    completion(TypingOutcome(completed: false, postedUTF16Units: 0))
                }
                return
            }
            guard initialDeliveryCheck?() ?? true else {
                NSLog("Velora: typing refused before the first key — "
                      + "the caller's delivery check declined (%ld chars pending)",
                      text.count)
                DispatchQueue.main.async {
                    completion(TypingOutcome(completed: false, postedUTF16Units: 0))
                }
                return
            }
            let source = CGEventSource(stateID: .combinedSessionState)
            let chunks = Self.unicodeTypingChunks(text)
            var postedUTF16Units = 0
            for var chunk in chunks {
                // A long insertion spans many events. Stop before each chunk
                // if the target or caller-owned progress changed so the tail
                // cannot spill after a focus, caret, or selection move.
                guard Self.deliveryAllowed(
                    targetBundleID: targetBundleID, targetElement: targetElement
                ), Self.continuationIsAllowed(
                    afterPostedUTF16Units: postedUTF16Units,
                    check: continuationDeliveryCheck)
                else {
                    NSLog("Velora: typing aborted at utf16=%ld/%ld — target no longer safe",
                          postedUTF16Units, text.utf16.count)
                    DispatchQueue.main.async {
                        completion(TypingOutcome(
                            completed: false,
                            postedUTF16Units: postedUTF16Units))
                    }
                    return
                }

                guard let down = CGEvent(
                          keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(
                          keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else {
                    DispatchQueue.main.async {
                        completion(TypingOutcome(
                            completed: false,
                            postedUTF16Units: postedUTF16Units))
                    }
                    return
                }
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                postedUTF16Units += chunk.count
                usleep(2000)
            }
            DispatchQueue.main.async {
                completion(TypingOutcome(
                    completed: true,
                    postedUTF16Units: postedUTF16Units))
            }
        }
    }

    /// Source-compatible adapter for callers whose independent continuation
    /// guard does not depend on typing progress.
    func insertViaTypingDetailed(
        _ text: String,
        targetBundleID: String? = nil,
        targetElement: AXUIElement? = nil,
        initialDeliveryCheck: (() -> Bool)? = nil,
        continuationDeliveryCheck: @escaping () -> Bool,
        completion: @escaping (TypingOutcome) -> Void
    ) {
        let progressCheck: (Int) -> Bool = { _ in continuationDeliveryCheck() }
        insertViaTypingDetailed(
            text,
            targetBundleID: targetBundleID,
            targetElement: targetElement,
            initialDeliveryCheck: initialDeliveryCheck,
            continuationDeliveryCheck: progressCheck,
            completion: completion)
    }

    /// Calls the continuation guard with the number of UTF-16 units already
    /// posted. Keeping the progress at this seam lets callers prove the exact
    /// expected caret and text prefix before every subsequent chunk.
    static func continuationIsAllowed(
        afterPostedUTF16Units postedUTF16Units: Int,
        check: ((Int) -> Bool)?
    ) -> Bool {
        check?(postedUTF16Units) ?? true
    }

    /// Applies a live revision as physical Backspace presses followed by
    /// layout-independent Unicode key events. The app, focused element,
    /// Secure Input state, and caller's physical-input generation are checked
    /// before every key so a changing focus cannot receive the remaining tail.
    func applyKeystrokeRevisionDetailed(
        _ revision: KeystrokeStreamRevision,
        targetBundleID: String,
        targetElement: AXUIElement,
        deliveryCheck: @escaping () -> Bool,
        deletionProgressCheck: @escaping (Int) -> Bool,
        completion: @escaping (KeystrokeRevisionOutcome) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            var postedDeletes = 0
            var postedUTF16Units = 0

            func finish(_ completed: Bool) {
                let outcome = KeystrokeRevisionOutcome(
                    completed: completed,
                    postedDeleteCount: postedDeletes,
                    postedUTF16Units: postedUTF16Units)
                let delay = completed ? 0.06 : 0
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + delay
                ) { completion(outcome) }
            }

            func deliveryAllowed() -> Bool {
                Self.deliveryAllowed(
                    targetBundleID: targetBundleID,
                    targetElement: targetElement)
                    && deliveryCheck()
            }

            guard deliveryAllowed() else {
                finish(false)
                return
            }
            let source = CGEventSource(stateID: .combinedSessionState)
            for _ in 0..<revision.deleteCount {
                guard deliveryAllowed(),
                      let down = CGEvent(
                        keyboardEventSource: source,
                        virtualKey: 51,
                        keyDown: true),
                      let up = CGEvent(
                        keyboardEventSource: source,
                        virtualKey: 51,
                        keyDown: false)
                else {
                    finish(false)
                    return
                }
                // Stream can run while its shortcut modifiers are physically
                // held. Never inherit those flags: Control-Backspace or
                // Option-Backspace can delete much more than one grapheme.
                down.flags = []
                up.flags = []
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                postedDeletes += 1
                // Backspace semantics are target-defined. Prove that exactly
                // one more grapheme disappeared before sending another, so a
                // control that deletes a word/cluster cannot reach user text.
                // Applying the posted event is asynchronous in real controls;
                // wait briefly for the exact expected state instead of
                // mistaking ordinary event-loop latency for ownership loss.
                let progressDeadline = DispatchTime.now()
                    + .milliseconds(100)
                var deletionApplied = false
                repeat {
                    guard deliveryAllowed() else {
                        finish(false)
                        return
                    }
                    if deletionProgressCheck(postedDeletes) {
                        deletionApplied = true
                        break
                    }
                    usleep(2_000)
                } while DispatchTime.now() < progressDeadline
                guard deletionApplied else {
                    finish(false)
                    return
                }
            }

            for var chunk in Self.unicodeTypingChunks(revision.insertion) {
                guard deliveryAllowed(),
                      let down = CGEvent(
                        keyboardEventSource: source,
                        virtualKey: 0,
                        keyDown: true),
                      let up = CGEvent(
                        keyboardEventSource: source,
                        virtualKey: 0,
                        keyDown: false)
                else {
                    finish(false)
                    return
                }
                down.keyboardSetUnicodeString(
                    stringLength: chunk.count,
                    unicodeString: &chunk)
                up.keyboardSetUnicodeString(
                    stringLength: chunk.count,
                    unicodeString: &chunk)
                down.flags = []
                up.flags = []
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                postedUTF16Units += chunk.count
                usleep(2_000)
            }
            finish(true)
        }
    }

    /// CGEvent consumes UTF-16, but an event must never end between a high and
    /// low surrogate. Keeping this helper deterministic also makes the emoji
    /// boundary contract directly testable without posting keyboard events.
    static func unicodeTypingChunks(_ text: String) -> [[UInt16]] {
        let units = Array(text.utf16)
        var chunks: [[UInt16]] = []
        var index = 0
        while index < units.count {
            var end = min(index + typingChunk, units.count)
            if end < units.count,
               (0xD800...0xDBFF).contains(units[end - 1]),
               (0xDC00...0xDFFF).contains(units[end]) {
                end -= 1
            }
            chunks.append(Array(units[index..<end]))
            index = end
        }
        return chunks
    }

    static func expectedTargetMatches(
        _ expected: AXUIElement?, current: AXUIElement?
    ) -> Bool {
        guard let expected else { return true }
        guard let current else { return false }
        return CFEqual(expected, current)
    }

    static func deliveryAllowed(
        targetBundleID: String?, targetElement: AXUIElement? = nil
    ) -> Bool {
        guard Permissions.accessibilityGranted, canPostEvents, !SecureInput.isActive else {
            return false
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let targetBundleID, frontmost?.bundleIdentifier != targetBundleID {
            return false
        }
        if let targetElement {
            guard let current = ScreenContext.focusedElement(of: frontmost),
                  CFEqual(current, targetElement)
            else { return false }
        }
        return true
    }
}
