// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import ApplicationServices
import CoreAudio
import Foundation

/// Everything around the action loop: the ledger, shortcuts, the CLI, and the
/// background route. The loop itself is tested in ActionScenarioSelftest and
/// its rules in ActionContractSelftest.
extension Selftest {

    // MARK: - Suite entry point

    static func testActionMode() {
        testActionScenarios()
        testActionContracts()
        testActionKeyVocabulary()
        testActionKeyOffMainThread()
        testAppMatching()
        testNativeMediaAutomation()
        testActionBrowserConsentBoundary()
        testAgentTaskLedger()
        testAgentSessionManagerKeepsTheCoreBoundary()
        testSecondaryHotkeyRouting()
        testActionShortcutSettingsMigration()
        testStreamDraftRevisionPolicy()
        testActionCLIParsing()
        testBackgroundActions()
        testSemanticActions()
        testForegroundFallback()
        testSystemProfile()
    }

    // MARK: - Agent ledger

    private static func testAgentTaskLedger() {
        let url = scratchFile("agent-ledger", "agent.sqlite3")
        var interruptedID = ""
        do {
            let store = AgentTaskStore(url: url, retentionDays: 14, maximumTasks: 2)
            var context = ActionContextSnapshot()
            context.brain.backend = .ollama
            guard case .success(let taskID) = store.begin(
                command: "draft hello to Himesh", context: context, execute: true, allowSend: true)
            else { expect(false, "the local agent ledger starts a durable task"); return }
            interruptedID = taskID
            store.recordTurn(taskID: taskID, report: ActionTurnReport(
                turn: 1, done: true, summary: "draft hello", stepCount: 3, ms: 1420, firstStepMs: 410,
                brain: "ollama:deepseek"))
            store.flush()
            expect(store.recent().first?.status == .running, "the local agent ledger records a live task")
            expectEqual(store.events(taskID: taskID).map(\.kind), ["started", "planner_turn"],
                        "the ledger appends compact lifecycle events in order")
            expectEqual(ActionTrace.recent(in: store).first?.planning,
                        "1 plan by ollama:deepseek, first step after 0.4 s",
                        "a trace says which model planned and how fast its first step came")
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            expect((attributes?[.posixPermissions] as? NSNumber)?.intValue == 0o600, "the agent ledger is owner-only")
        }
        let recovered = AgentTaskStore(url: url, retentionDays: 14, maximumTasks: 2)
        expect(recovered.recent().first(where: { $0.id == interruptedID })?.status == .interrupted,
               "a task abandoned by a terminated app is marked interrupted")
        let context = ActionContextSnapshot()
        if case .success(let unverifiedID) = recovered.begin(
            command: "open example", context: context, execute: true, allowSend: false) {
            let target = ActionCompletionTarget(
                appName: "TextEdit", bundleID: "com.apple.TextEdit", pid: 500, windowID: 77,
                processIdentity: CuaProcessIdentity(pid: 500, startSeconds: 7, startMicroseconds: 11))
            recovered.finish(taskID: unverifiedID, result: .performedUnverified(
                goal: "open example", trace: ["open_url https"], target: target), durationMs: 4)
            recovered.flush()
            expect(recovered.recent().first(where: { $0.id == unverifiedID })?.status == .unverified,
                   "the ledger stores performed-but-unverified as its own status")
            let finished = recovered.events(taskID: unverifiedID).first { $0.kind == "finished" }
            let payload = finished?.payload.data(using: .utf8).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            let receipt = payload?["target"] as? [String: Any]
            expect(receipt?["bundle_id"] as? String == "com.apple.TextEdit" && receipt?["pid"] as? Int == 500
                   && receipt?["window_id"] as? Int == 77 && receipt?["process_start_seconds"] as? Int == 7
                   && receipt?["process_start_microseconds"] as? Int == 11,
                   "the durable finish receipt retains exact target ownership")
        } else {
            expect(false, "the ledger starts the unverified fixture")
        }
        for index in 0..<3 {
            guard case .success(let id) = recovered.begin(
                command: "task \(index)", context: context, execute: false, allowSend: false)
            else { expect(false, "the recovered ledger accepts task \(index)"); continue }
            recovered.finish(taskID: id, result: .completed(goal: "task \(index)", trace: ["receipt \(index)"]),
                             durationMs: index)
            recovered.flush()
        }
        expect(recovered.recent(limit: 10).count == 2, "the agent ledger enforces its task-count memory bound")
        // A trace shows what ran, or why it did not.
        let shown = ActionTrace.recent(in: recovered).first
        expect(shown?.outcome == "Done" && shown?.steps == ["receipt 2"] && shown?.failed == false
               && shown?.planning == "Ran without a model", "a trace lists its steps, got \(String(describing: shown))")
    }

    private static func testAgentSessionManagerKeepsTheCoreBoundary() {
        let store = AgentTaskStore(url: scratchFile("agent-manager", "agent.sqlite3"),
                                   retentionDays: 14, maximumTasks: 10)
        let core = FakeAgentActionCore()
        let manager = AgentSessionManager(core: core, store: store)
        var completed = false
        manager.perform(transcript: "open Slack", context: ActionContextSnapshot(), execute: true, sends: .ask) {
            if case .completed = $0 { completed = true }
        }
        expect(core.performCount == 1 && manager.isRunning,
               "the agent lifecycle delegates execution to the existing core")
        var overlapRefused = false
        manager.perform(transcript: "open Mail", context: ActionContextSnapshot()) {
            if case .failed = $0 { overlapRefused = true }
        }
        expect(overlapRefused && core.performCount == 1, "the agent lifecycle refuses an overlapping task")
        manager.handle(.actionTurn(id: "stale-engine-task", report: ActionTurnReport(turn: 9, done: true, ms: 999)))
        manager.handle(.actionTurn(id: "engine-task", report: ActionTurnReport(
            turn: 1, done: true, summary: "open Slack", stepCount: 1, ms: 17)))
        expect(!manager.answerHold(true) && core.answers == [true], "with nothing asked, a yes is for nothing")
        manager.cancel()
        expect(core.handledEvents == 2 && core.cancelCount == 1,
               "events and cancellation still cross the single core boundary")
        core.complete(.completed(goal: "open Slack", trace: ["open_app Slack"]))
        expect(waitUntil { completed }, "completion waits for the durable receipt commit")
        let row = store.recent().first
        expect(completed && row?.status == .completed && row?.goal == "open Slack",
               "the separate lifecycle persists the core's verified outcome")
        let events = row.map { store.events(taskID: $0.id) } ?? []
        let kinds = events.map(\.kind)
        expect(kinds.contains("planner_turn") && kinds.contains("cancel_requested") && kinds.contains("receipt"),
               "the durable ledger records planner, cancellation, and receipts")
        let turns = events.filter { $0.kind == "planner_turn" }
        expect(turns.count == 1 && turns.first?.turn == 1, "the ledger ignores stale turns the core would reject")

        // A directory where the database should be: the ledger cannot open.
        let blockedCore = FakeAgentActionCore()
        let blocked = AgentSessionManager(
            core: blockedCore, store: AgentTaskStore(url: scratchDirectory("agent-unavailable")))
        var unavailableReason = ""
        blocked.perform(transcript: "open Calendar", context: ActionContextSnapshot()) {
            if case .failed(let reason, _) = $0 { unavailableReason = reason }
        }
        expect(blockedCore.performCount == 0 && unavailableReason.contains("ledger"),
               "a privileged action cannot start without its durable ledger")
    }

    // MARK: - Hotkey routing

    /// Action Mode added a third hotkey, which turned the monitor's one
    /// hard-coded "edit" slot into a role table. A chord must reach exactly
    /// one feature.
    private static func testSecondaryHotkeyRouting() {
        expect(SecondaryHotkeyRole.allCases.map(\.rawValue).contains("proofread"),
               "selected-text proofreading has an independent hotkey role")
        func makeMonitor(_ hotkey: Hotkey, _ secondary: [SecondaryHotkeyRole: Hotkey])
            -> (HotkeyMonitor, HotkeySelftestDelegate) {
            let monitor = HotkeyMonitor()
            let probe = HotkeySelftestDelegate()
            monitor.delegate = probe
            monitor.hotkey = hotkey
            monitor.secondaryHotkeys = secondary
            return (monitor, probe)
        }
        func press(_ monitor: HotkeyMonitor, _ keyCode: Int64, _ chord: Hotkey) -> Bool {
            monitor.handleKeyDown(keyCode: keyCode, flags: chord.modifiers, isRepeat: false,
                                  invalidateContinuation: false)
        }

        // Each chord is suppressed and reaches its own role, down and up, and no other role.
        let (all, probe) = makeMonitor(.rightOption, [.edit: .optionShiftE, .proofread: .controlShiftG,
                                                  .stream: .controlShiftS, .action: .optionShiftA])
        let chords: [(role: String, keyCode: Int64, chord: Hotkey, down: KeyPath<HotkeySelftestDelegate, Int>,
                      up: KeyPath<HotkeySelftestDelegate, Int>)] = [
            ("stream", 1, .controlShiftS, \.streamHotkeyDownCount, \.streamHotkeyUpCount),
            ("proofread", 5, .controlShiftG, \.proofreadHotkeyDownCount, \.proofreadHotkeyUpCount),
            ("action", 0, .optionShiftA, \.actionHotkeyDownCount, \.actionHotkeyUpCount),
            ("edit", 14, .optionShiftE, \.editHotkeyDownCount, \.editHotkeyUpCount),
        ]
        for (role, keyCode, chord, down, up) in chords {
            let others = chords.map(\.down).filter { $0 != down }
            let before = others.map { probe[keyPath: $0] }
            expect(press(all, keyCode, chord), "the \(role) combo is suppressed by a filtering tap")
            expect(waitUntil { probe[keyPath: down] == 1 }, "the \(role) hotkey callback is delivered")
            expect(others.map { probe[keyPath: $0] } == before, "the \(role) combo fires no other role")
            expect(all.handleKeyUp(keyCode: keyCode), "the \(role) key-up is suppressed")
            expect(waitUntil { probe[keyPath: up] == 1 }, "the \(role) key-up is delivered")
        }

        // Two roles on one chord resolve to the first, rather than firing both from one keypress.
        let (collided, collidedProbe) = makeMonitor(.rightOption, [.edit: .optionShiftE, .action: .optionShiftE])
        _ = press(collided, 14, .optionShiftE)
        expect(waitUntil { collidedProbe.editHotkeyDownCount == 1 }, "a collided chord fires the first role")
        expect(collidedProbe.actionHotkeyDownCount == 0, "a collided chord never fires both features at once")
        _ = collided.handleKeyUp(keyCode: 14)

        // The dictation hotkey outranks a secondary bound to the same chord.
        let (shadowed, shadowedProbe) = makeMonitor(.optionShiftA, [.action: .optionShiftA])
        _ = press(shadowed, 0, .optionShiftA)
        expect(waitUntil { shadowedProbe.hotkeyDownCount == 1 }, "dictation wins when a secondary shares its chord")
        expect(shadowedProbe.actionHotkeyDownCount == 0, "the shadowed secondary role stays silent")
        _ = shadowed.handleKeyUp(keyCode: 0)

        // Rebinding one role must not strand a hold in progress on another.
        let (rebound, reboundProbe) = makeMonitor(.rightOption, [.edit: .optionShiftE, .action: .optionShiftA])
        _ = press(rebound, 14, .optionShiftE)
        expect(waitUntil { reboundProbe.editHotkeyDownCount == 1 }, "the edit hold started")
        rebound.secondaryHotkeys = [.edit: .optionShiftE, .action: .f19]
        expect(rebound.handleKeyUp(keyCode: 14), "rebinding Action Mode does not strand an Edit hold mid-press")
        expect(waitUntil { reboundProbe.editHotkeyUpCount == 1 }, "the stranded-hold guard delivers the edit key-up")
    }

    // MARK: - Settings migration

    private static func testActionShortcutSettingsMigration() {
        func shortcuts(_ json: String) -> SettingsDocument.Shortcuts? {
            try? JSONDecoder().decode(SettingsDocument.Shortcuts.self, from: Data(json.utf8))
        }
        // Settings written before Action Mode have no `action` keys: decoding fills defaults rather
        // than failing and resetting every other preference.
        guard let legacy = shortcuts("""
        {"dictation":{"keyCode":61,"modifiers":524288,"isModifierOnly":true},
         "editSelection":{"keyCode":14,"modifiers":655360,"isModifierOnly":false},
         "voiceEdit":true,"behavior":"hold"}
        """) else { expect(false, "a pre-Action settings file still decodes"); return }
        expect(legacy.dictation == .rightOption, "the existing hotkey survives the upgrade")
        expect(legacy.voiceEdit, "the existing Voice Edit preference survives")
        expect(legacy.proofreadSelection == .controlShiftG, "a missing proofread hotkey defaults to ⌃⇧G")
        expect(legacy.proofreadEnabled, "selected-text proofreading is on after an upgrade")
        expect(legacy.streamTyping == .controlShiftS, "a missing Stream Typing hotkey gets the collision-safe default")
        expect(legacy.streamTypingEnabled, "Stream Typing is on after an upgrade")
        expect(legacy.action == SettingsDocument.Shortcuts.defaultActionHotkey,
               "a missing action hotkey defaults to ⌃⇧A")
        expect(legacy.actionsEnabled, "Action Mode is on by default after an upgrade")

        let streamCollision = shortcuts("""
        {"dictation":{"keyCode":1,"modifiers":393216,"isModifierOnly":false},
         "editSelection":{"keyCode":14,"modifiers":655360,"isModifierOnly":false},
         "voiceEdit":true,"behavior":"hold",
         "action":{"keyCode":0,"modifiers":393216,"isModifierOnly":false},"actionsEnabled":true}
        """)
        expect(streamCollision.map { $0.streamTyping != $0.dictation } == true,
               "a pre-Stream shortcut collision receives a deterministic spare")
        let proofreadCollision = shortcuts("""
        {"dictation":{"keyCode":5,"modifiers":393216,"isModifierOnly":false},
         "editSelection":{"keyCode":14,"modifiers":655360,"isModifierOnly":false},
         "voiceEdit":true,"behavior":"hold",
         "streamTyping":{"keyCode":1,"modifiers":393216,"isModifierOnly":false},"streamTypingEnabled":true,
         "action":{"keyCode":0,"modifiers":393216,"isModifierOnly":false},"actionsEnabled":true}
        """)
        expect(proofreadCollision.map { $0.proofreadSelection != $0.dictation } == true,
               "a pre-Proofread collision receives a deterministic spare")
        expect(proofreadCollision.map { !$0.proofreadSelection.isModifierOnly } == true,
               "an upgraded one-shot proofread shortcut is never a bare modifier")

        var custom = SettingsDocument.Shortcuts.defaults
        custom.action = .f19
        custom.proofreadSelection = .optionShiftA
        custom.actionsEnabled = false
        custom.actionBrain = ActionBrain(
            backend: .ollama, ollamaHost: "https://ollama.example:8443", ollamaModel: "qwen3.5:4b")
        let encoded = try? JSONEncoder().encode(custom)
        expect(encoded.flatMap { try? JSONDecoder().decode(SettingsDocument.Shortcuts.self, from: $0) } == custom,
               "a customized action hotkey and planner round-trip")

        // Planning stays on this Mac until the user picks otherwise.
        expect(legacy.actionBrain == ActionBrain() && !legacy.actionBrain.isRemote,
               "an upgrade keeps planning on this Mac")
        let odd = shortcuts("""
        {"dictation":{"keyCode":61,"modifiers":524288,"isModifierOnly":true},
         "editSelection":{"keyCode":14,"modifiers":655360,"isModifierOnly":false},
         "voiceEdit":true,"behavior":"hold","actionBrainBackend":"skynet",
         "actionOllamaHost":"file:///etc/passwd","actionOllamaModel":"rm -rf; echo"}
        """)
        expect(odd?.actionBrain == ActionBrain(), "a planner, server or model that makes no sense falls back")
        expectTable("an Ollama server is a scheme, a host and a port", [
            ("localhost:11434", "http://localhost:11434"), (" https://box.local/ ", "https://box.local"),
            ("http://127.0.0.1:11434", "http://127.0.0.1:11434"), ("", nil), ("ftp://box", nil),
            ("http://user:pass@box", nil), ("http://box/api?x=1", nil),
        ]) { ActionBrain.cleanHost($0) }
        expectTable("a model name is one word", [
            ("deepseek-v4.1-flash:1214-cloud", "deepseek-v4.1-flash:1214-cloud"), (" qwen3.5:4b ", "qwen3.5:4b"),
            ("two words", nil), ("$(whoami)", nil), ("", nil),
        ]) { ActionBrain.cleanModel($0) }
        expectTable("the privacy note follows where the screen text goes", [
            (ActionBrain(), false), (ActionBrain(backend: .claude), true),
            (ActionBrain(backend: .ollama), true), (ActionBrain(backend: .ollama, ollamaModel: "qwen3.5:4b"), false),
            (ActionBrain(backend: .ollama, ollamaHost: "http://10.0.0.4:11434", ollamaModel: "qwen3.5:4b"), true),
        ]) { $0.isRemote }
    }

    /// A text field that keystroke revisions edit grapheme by grapheme,
    /// checking ownership after each Backspace as the real delivery does.
    private final class StreamFakeField {
        var text = ""

        func apply(_ revision: KeystrokeStreamRevision, progress: (Int) -> Bool,
                   completion: (TextInserter.KeystrokeRevisionOutcome) -> Void) {
            var characters = Array(text)
            for deleted in stride(from: 1, through: revision.deleteCount, by: 1) {
                characters.removeLast()
                text = String(characters)
                guard progress(deleted) else {
                    return completion(.init(completed: false, postedDeleteCount: deleted, postedUTF16Units: 0))
                }
            }
            text += revision.insertion
            completion(.init(completed: true, postedDeleteCount: revision.deleteCount,
                             postedUTF16Units: revision.insertion.utf16.count))
        }
    }

    private static func testStreamDraftRevisionPolicy() {
        let routes: [(bundleID: String, native: Bool, keystroke: Bool, preview: Bool,
                      expected: StreamTargetRouting.Route, why: String)] = [
            (SublimeTextSelectionBridge.bundleID, false, true, false, .sublime,
             "Sublime routes through its exact bridge when AX exposes only a window"),
            ("com.apple.TextEdit", true, true, false, .accessibility,
             "native editable controls keep the direct Accessibility stream path"),
            ("com.example.opaque", false, true, false, .keystroke,
             "an editable field without an exact AX range uses guarded keystroke revisions"),
            ("com.cmuxterm.app", false, false, true, .preview,
             "an opaque terminal receives a live HUD preview without blind backspaces"),
            ("com.example.opaque", false, false, false, .unavailable,
             "a focused non-input surface is rejected instead of receiving backspaces"),
        ]
        for row in routes {
            expectEqual(StreamTargetRouting.route(bundleID: row.bundleID, nativeTargetAvailable: row.native,
                                                  keystrokeTargetAvailable: row.keystroke,
                                                  previewTargetAvailable: row.preview), row.expected, row.why)
        }
        let deltas: [(from: String, to: String, expected: KeystrokeStreamRevision, why: String)] = [
            ("hello", "hello world", .init(deleteCount: 0, insertion: " world"),
             "an extending partial types only its new suffix"),
            ("hello world", "hello there", .init(deleteCount: 5, insertion: "there"),
             "a corrected partial backspaces only the changed grapheme suffix"),
            ("go 👨‍👩‍👧", "go 🙂", .init(deleteCount: 1, insertion: "🙂"),
             "a composed emoji is one physical Backspace revision"),
        ]
        for row in deltas {
            expectEqual(KeystrokeStreamRevision.delta(from: row.from, to: row.to), row.expected, row.why)
        }
        let captures: [(role: String, proven: Bool, range: Int?, expected: Bool, why: String)] = [
            (kAXTextAreaRole, true, 0, true, "an editable text area with a readable empty caret may use keystrokes"),
            (kAXTextAreaRole, true, nil, false,
             "selected text alone is insufficient without a readable caret position"),
            (kAXTextFieldRole, true, 4, false, "conflicting selection metadata cannot erase four selected characters"),
            ("AXGroup", true, 0, false, "a settable non-text surface cannot receive Stream backspaces"),
            (kAXTextFieldRole, false, 0, false, "a read-only text field cannot receive Stream keystrokes"),
        ]
        for row in captures {
            expect(KeystrokeStreamTargetPolicy.mayCapture(role: row.role, editabilityProven: row.proven,
                                                          selectedRangeLength: row.range, selectedText: "")
                   == row.expected, row.why)
        }
        for (bundleID, expected, why) in [
            ("com.cmuxterm.app", true, "a known opaque terminal may use a non-mutating live preview"),
            ("com.example.opaque", false, "an unknown opaque canvas cannot opt into terminal preview"),
        ] {
            expect(StreamPreviewTargetPolicy.mayCapture(
                bundleID: bundleID, role: kAXTextAreaRole, editabilityProven: true, selectedRangeLength: 0,
                allowedBundleIDs: AppConfig.defaultTypingFallbackApps) == expected, why)
        }
        expect(KeystrokeStreamDraftPolicy.acceptsProvisional(String(repeating: "a", count: 500))
               && !KeystrokeStreamDraftPolicy.acceptsProvisional(String(repeating: "a", count: 501)),
               "keystroke drafts are bounded before cancellation can require a key storm")
        for (matches, why) in [
            (true, "an unchanged opaque terminal field remains eligible for final insertion"),
            (false, "switching fields inside the same terminal app invalidates preview ownership"),
        ] {
            expect(StreamPreviewOwnershipPolicy.isCurrent(
                capturedGeneration: 7, currentGeneration: 7, capturedBundleID: "com.cmuxterm.app",
                frontmostBundleID: "com.cmuxterm.app", focusedElementMatches: matches) == matches, why)
        }

        let previewElement = AXUIElementCreateApplication(getpid())
        let previewTarget = ScreenStreamPreviewTarget(bundleID: "com.cmuxterm.app", element: previewElement)
        var previewText = ""
        let previewSession = StreamPreviewTypingSession(target: previewTarget, ownershipCheck: { true }) {
            previewText = $0
        }
        previewSession.update("meet at 3", mode: nil)
        previewSession.update("meet at 6", mode: nil)
        expect(previewText == "meet at 6" && previewSession.hasRenderedDraft,
               "opaque-target preview replaces its owned HUD text as hypotheses change")
        var previewFinish: StreamTypingSession.FinishResult?
        previewSession.finish("Meet at 6.", mode: nil) { previewFinish = $0 }
        expect(previewText.isEmpty && !previewSession.hasRenderedDraft && previewFinish == .unavailable
               && previewSession.finalInsertionTarget.map { CFEqual($0.element, previewElement) } == true,
               "preview clears and carries its exact field into normal final insertion")
        expect(!TextInserter.expectedTargetMatches(previewElement,
                                                  current: AXUIElementCreateApplication(getpid() + 1)),
               "a same-app field switch after preview completion blocks final delivery")
        let previewInputGeneration = UserInputActivity.snapshot()
        let movedPreviewSession = StreamPreviewTypingSession(
            target: previewTarget, inputGeneration: previewInputGeneration,
            ownershipCheck: { StreamInputOwnership.isCurrent(previewInputGeneration) }, render: { _ in })
        UserInputActivity.mark()
        var movedPreviewFinish: StreamTypingSession.FinishResult?
        movedPreviewSession.finish("Must only be copied", mode: nil) { movedPreviewFinish = $0 }
        expect(movedPreviewFinish == .ownershipLost,
               "physical input during terminal preview prevents a later final insertion")

        let fakeTarget = ScreenKeystrokeStreamTarget(bundleID: "com.example.fixture",
                                                     element: AXUIElementCreateApplication(getpid()),
                                                     location: 0, boundary: nil)
        let nothingPosted = TextInserter.KeystrokeRevisionOutcome(completed: false, postedDeleteCount: 0,
                                                                  postedUTF16Units: 0)
        func keystrokeSession(owns: @escaping (String) -> Bool,
                              deliver: @escaping KeystrokeStreamTypingSession.RevisionDelivery)
            -> KeystrokeStreamTypingSession {
            KeystrokeStreamTypingSession(target: fakeTarget, ownershipCheck: owns, safetyCheck: { true },
                                         revisionDelivery: deliver)
        }
        let field = StreamFakeField()
        let keystrokes = keystrokeSession(owns: { field.text == $0 }) {
            revision, deliveryCheck, progress, completion in
            guard deliveryCheck() else { return completion(nothingPosted) }
            field.apply(revision, progress: progress, completion: completion)
        }
        keystrokes.update("hello world", mode: nil)
        keystrokes.update("hello there", mode: nil)
        var keystrokeFinish: StreamTypingSession.FinishResult?
        keystrokes.finish("Hello there.", mode: nil) { keystrokeFinish = $0 }
        expect(field.text == "Hello there." && keystrokeFinish == .applied,
               "keystroke partials revise in place through a fully changed polished final")
        var keystrokeCancel: StreamTypingSession.CancellationResult?
        keystrokes.cancel { keystrokeCancel = $0 }
        expect(field.text.isEmpty && keystrokeCancel == .restored,
               "cancelling a verified keystroke draft removes only that draft")

        // A custom text control whose first Backspace removes the whole two-grapheme draft.
        var aggressiveDocument = "X"
        var aggressiveDeleteEvents = 0
        let aggressive = keystrokeSession(owns: { aggressiveDocument == "X" + $0 }) {
            revision, _, progress, completion in
            guard revision.deleteCount > 0 else {
                aggressiveDocument += revision.insertion
                return completion(.init(completed: true, postedDeleteCount: 0,
                                        postedUTF16Units: revision.insertion.utf16.count))
            }
            aggressiveDocument = "X"
            aggressiveDeleteEvents = 1
            completion(.init(completed: progress(1), postedDeleteCount: 1, postedUTF16Units: 0))
        }
        aggressive.update("ab", mode: nil)
        aggressive.update("", mode: nil)
        expect(aggressiveDocument == "X" && aggressiveDeleteEvents == 1,
               "ownership is checked after each Backspace before user text can be deleted")

        let inFlightField = StreamFakeField()
        var deferred: (revision: KeystrokeStreamRevision,
                       completion: (TextInserter.KeystrokeRevisionOutcome) -> Void)?
        var inFlightDeliveryCount = 0
        let inFlight = keystrokeSession(owns: { inFlightField.text == $0 }) {
            revision, deliveryCheck, progress, completion in
            inFlightDeliveryCount += 1
            guard inFlightDeliveryCount > 1 else {
                if deliveryCheck() { deferred = (revision, completion) }
                return
            }
            inFlightField.apply(revision, progress: progress, completion: completion)
        }
        inFlight.update("hello", mode: nil)
        var inFlightCancellation: StreamTypingSession.CancellationResult?
        inFlight.cancel { inFlightCancellation = $0 }
        if let (revision, completion) = deferred {
            inFlightField.text += revision.insertion
            completion(.init(completed: true, postedDeleteCount: revision.deleteCount,
                             postedUTF16Units: revision.insertion.utf16.count))
        }
        expect(inFlightField.text.isEmpty && inFlightCancellation == .restored && inFlightDeliveryCount == 2,
               "cancel waits for an in-flight revision, then removes the verified draft")

        let unavailable = keystrokeSession(owns: { _ in true }) { _, _, _, completion in completion(nothingPosted) }
        unavailable.update("partial", mode: nil)
        var unavailableFinish: StreamTypingSession.FinishResult?
        unavailable.finish("final", mode: nil) { unavailableFinish = $0 }
        expect(unavailableFinish == .unavailable,
               "a first keystroke write that posts nothing retains normal final insertion")

        var recoveredDocument = ""
        var deliveryAttempt = 0
        let recovered = keystrokeSession(owns: { recoveredDocument == $0 }) { revision, _, _, completion in
            deliveryAttempt += 1
            guard deliveryAttempt > 1 else { return completion(nothingPosted) }
            recoveredDocument = revision.insertion
            completion(.init(completed: true, postedDeleteCount: revision.deleteCount,
                             postedUTF16Units: revision.insertion.utf16.count))
        }
        recovered.update("missed partial", mode: nil)
        var recoveredFinish: StreamTypingSession.FinishResult?
        recovered.finish("final", mode: nil) { recoveredFinish = $0 }
        expect(recoveredDocument == "final" && recoveredFinish == .applied,
               "a zero-event partial failure does not poison a later successful final")

        let longField = StreamFakeField()
        let longFinal = keystrokeSession(owns: { longField.text == $0 }) { revision, _, progress, completion in
            longField.apply(revision, progress: progress, completion: completion)
        }
        longFinal.update(String(repeating: "d", count: 500), mode: nil)
        var longFinalResult: StreamTypingSession.FinishResult?
        longFinal.finish(String(repeating: "z", count: 501), mode: nil) { longFinalResult = $0 }
        expect(longField.text.isEmpty && longFinalResult == .unavailable,
               "a long final removes the bounded draft before normal one-shot insertion")

        let capturedInputGeneration = UserInputActivity.snapshot()
        expect(StreamInputOwnership.isCurrent(capturedInputGeneration),
               "a Sublime stream initially owns the physical-input generation")
        UserInputActivity.mark()
        expect(!StreamInputOwnership.isCurrent(capturedInputGeneration),
               "any later physical input permanently invalidates Sublime stream ownership")
        expect(SublimeStreamCancelRetryPolicy.shouldRetry(.unknown, attemptsRemaining: 4),
               "an unconfirmed Sublime cancel is retried while its token is recoverable")
        expect(!SublimeStreamCancelRetryPolicy.shouldRetry(.unknown, attemptsRemaining: 0),
               "an unconfirmed Sublime cancel retry remains bounded")
        expect(SublimeStreamCompletionPolicy.source(currentIsFinal: false, pendingIsFinal: true) == .pending,
               "ownership loss reports a queued final after an in-flight partial")
        expect(SublimeStreamCompletionPolicy.completesCancellation(cancelRequested: true, duringOwnershipRestore: true),
               "cancel during ownership restore always releases the controller")
        let peers: [(parent: pid_t, signed: Bool, trusted: Bool, why: String)] = [
            (42, true, true, "the connected signed Sublime plugin child is accepted"),
            (7, true, false, "a signed plugin host from another editor process is rejected"),
            (42, false, false, "an unsigned server cannot impersonate Sublime's bridge"),
        ]
        for (parent, signed, trusted, why) in peers {
            expect(SublimeBridgePeerPolicy.isTrusted(peerPID: 91, parentPID: parent, expectedParentPID: 42,
                                                     signatureValid: signed) == trusted, why)
        }

        var plan = StreamDraftPlan()
        expect(plan.next("hello", ownershipValid: true) == .insert("hello"),
               "a stream draft inserts its first provisional transcript once")
        plan.commit("hello")
        expect(plan.next("hello", ownershipValid: true) == .noChange, "an identical provisional transcript is idempotent")
        expect(plan.next("hello world", ownershipValid: true) == .replace(previous: "hello", with: "hello world"),
               "a newer provisional transcript replaces the exact owned draft")
        plan.commit("hello world")
        expect(plan.next("polished final", ownershipValid: false) == .abandon,
               "cursor or text drift abandons replacement before the final")
        expect(plan.next("anything", ownershipValid: true) == .abandon,
               "an abandoned live range can never be reclaimed blindly")
        var lostBeforeFirstDraft = StreamDraftPlan()
        expect(lostBeforeFirstDraft.next("final", ownershipValid: false) == .abandon
               && lostBeforeFirstDraft.abandonment == .ownershipLost,
               "ownership loss before the first partial is not mistaken for unavailable streaming")
        var failedFirst = StreamDraftPlan()
        expect(failedFirst.next("partial", ownershipValid: true) == .insert("partial"),
               "the failed-first-write fixture begins with a provisional insertion")
        failedFirst.abandonAfterFailedDelivery(postedUTF16Units: 1, ownershipStillValid: false)
        expect(failedFirst.next("polished", ownershipValid: true) == .abandon
               && failedFirst.abandonment == .ownershipLost,
               "a partial first write remains ownership-lost when the later final arrives")

        var simulatedClipboard = "before"
        StreamFinalOutputStagingPolicy.stage("final", alreadyStaged: false, write: { simulatedClipboard = $0 })
        simulatedClipboard = "new user copy"
        StreamFinalOutputStagingPolicy.stage("final", alreadyStaged: true, write: { simulatedClipboard = $0 })
        expect(simulatedClipboard == "new user copy",
               "an asynchronous Stream fallback does not overwrite a newer clipboard copy")
        expect(StreamInteractionGate.actionRequestIsBusy(phaseIsIdle: true, cancellationInFlight: true,
                                                         actionIsRunning: false),
               "Action Mode stays busy until Stream cancellation restoration completes")
        expect(!StreamInteractionGate.actionRequestIsBusy(phaseIsIdle: true, cancellationInFlight: false,
                                                          actionIsRunning: false),
               "Action Mode becomes available after Stream restoration releases ownership")
        expect(StreamInteractionGate.selectionEditIsBusy(phaseIsIdle: true, cancellationInFlight: false,
                                                         actionIsRunning: true),
               "selected-text edits wait until Action Mode releases UI ownership")
        expect(StreamTypingFinalPolicy.shouldDeferFinal(session: "stream-1", cancellationSession: "stream-1"),
               "a final for the restoring Stream session is deferred")
        expect(!StreamTypingFinalPolicy.shouldDeferFinal(session: "new-session", cancellationSession: "stream-1"),
               "an unrelated final is not captured by an old Stream restoration")
        expect(StreamTypingFinalPolicy.restorationDecision(originalIsCurrent: false, attemptsRemaining: 2) == .retry
               && StreamTypingFinalPolicy.restorationDecision(originalIsCurrent: true, attemptsRemaining: 1)
                   == .restored,
               "delayed AX restoration retries until the exact original selection appears")
        expect(StreamTypingFinalPolicy.restorationDecision(originalIsCurrent: false, attemptsRemaining: 0) == .failed
               && !StreamTypingFinalPolicy.commandMayExecute(after: .failed)
               && StreamTypingFinalPolicy.commandMayExecute(after: .noDraft),
               "failed restoration never authorizes a command while a no-draft cancellation can")
        // The insertion fallback may run after final delivery started, even when cancellation races the AX
        // completion; it must not write a second History row for the already-durable final.
        let historyWrites = [false, true].filter { StreamTypingFinalPolicy.shouldRecordHistory(alreadyRecorded: $0) }
        expect(historyWrites.count == 1,
               "a Stream final is retained exactly once across asynchronous fallback or cancellation")

        let unicode = String(repeating: "a", count: 19) + "🙂" + " suffix"
        let chunks = TextInserter.unicodeTypingChunks(unicode)
        expect(chunks.flatMap { $0 }.elementsEqual(unicode.utf16),
               "Unicode typing chunks preserve every UTF-16 unit in order")
        expect(chunks.allSatisfy { chunk in
            let decoded = String(decoding: chunk, as: UTF16.self)
            return decoded.utf16.elementsEqual(chunk) && !decoded.contains("\u{FFFD}")
        }, "Unicode typing never splits an emoji surrogate pair across events")
        var observedTypingProgress: Int?
        let continuationAllowed = TextInserter.continuationIsAllowed(afterPostedUTF16Units: 20) {
            observedTypingProgress = $0
            return false
        }
        expect(!continuationAllowed && observedTypingProgress == 20,
               "every typing continuation receives the exact posted UTF-16 progress")
        let longActionText = String(repeating: "a", count: 41) + "🙂"
        expect(ActionTypingProgress.expectedDraft(priorDraft: "old-", insertion: longActionText, postedUTF16Units: 20)
               == "old-" + String(repeating: "a", count: 20),
               "Action typing proves the exact draft plus already-posted chunk prefix")
        expect(ActionTypingProgress.expectedDraft(priorDraft: "old-", insertion: longActionText,
                                                  postedUTF16Units: 42) == nil,
               "Action typing refuses progress that splits an inserted surrogate pair")
    }

    // MARK: - CLI / control surface

    private static func testActionCLIParsing() {
        let parses: [(argv: [String], expected: CLICommand?, why: String)] = [
            (["action", "open", "WhatsApp"], .action(text: "open WhatsApp", execute: false, allowSend: false),
             "a bare action command plans without executing"),
            (["action", "open", "WhatsApp", "--execute"],
             .action(text: "open WhatsApp", execute: true, allowSend: false),
             "--execute opts in to carrying the plan out, but not to sending"),
            (["action", "message Priya hi", "--allow-send"],
             .action(text: "message Priya hi", execute: true, allowSend: true),
             "--allow-send is the separate, explicit consent to message someone"),
            (["action"], nil, "action without a command is rejected"),
            (["action", "--bogus", "x"], nil, "unknown options are rejected"),
        ]
        for (argv, expected, why) in parses { expectEqual(try? CLIInvocation.parse(argv).command, expected, why) }

        // The router must refuse an over-long command and an absent capability.
        let history = HistoryStore(url: scratchFile("action-cli", "history.sqlite3"))
        func send(_ router: LocalControlRouter, _ arguments: [String: Any]) -> ControlResponse? {
            var response: ControlResponse?
            _ = router.handle(ControlRequest(id: "1", command: "action", arguments: arguments)) { response = $0 }
            return response
        }
        let bare = LocalControlRouter(history: history, accessEnabled: { true }, engineReady: { true },
                                      typingWPM: { 40 })
        expect(send(bare, ["text": "open Slack"])?.failure?.code == "capability_unavailable",
               "action is refused when the app exposes no action capability")
        var received: [String: Any] = [:]
        func live(access: Bool = true) -> LocalControlRouter {
            LocalControlRouter(history: history, accessEnabled: { access }, engineReady: { true }, typingWPM: { 40 },
                               action: { arguments, completion in
                                   received = arguments
                                   completion(.success(["ok": true]))
                                   return {}
                               })
        }
        func forwarded(_ arguments: [String: Any]) -> [String: Any] {
            received = [:]
            _ = send(live(), arguments)
            return received
        }
        expect(forwarded(["text": "open Slack"])["execute"] as? Bool == false,
               "the router defaults to planning, never executing")
        expect(forwarded(["text": "message Priya", "execute": true])["allow_send"] as? Bool == false,
               "executing does not by itself permit a plan that messages someone")
        expect(forwarded(["text": "open Slack", "execute": true])["execute"] as? Bool == true,
               "an explicit execute flag reaches the app")
        let tooLong = String(repeating: "x", count: LocalControlRouter.maxActionCommandCharacters + 1)
        expect(send(live(), ["text": tooLong])?.failure?.code == "invalid_arguments",
               "an over-long action command is rejected before it reaches the app")
        expect(send(live(access: false), ["text": "open Slack"])?.failure?.code == "access_disabled",
               "actions are refused while local agent access is off")
    }

    private static func testActionKeyVocabulary() {
        let codes: [(String, CGKeyCode?)] = [("return", 36), ("escape", 53), ("f12", 111), ("banana", nil)]
        expectTable("ActionKey.keyCode", codes) { ActionKey.keyCode(for: $0) }
        expect(ActionKey.keyCode(for: "K") == ActionKey.keyCode(for: "k"), "key names are case-insensitive")
        expect(ActionModifier.flags(for: ["cmd", "shift"]) == [.maskCommand, .maskShift], "modifier flags combine")
        expect(ActionModifier.flags(for: ["nonsense"]).isEmpty, "unknown modifiers contribute no flags")
        // Every name the engine may emit must map, or a plan dies mid-flight.
        for name in ActionKey.allNames {
            expect(ActionKey.keyCode(for: name) != nil, "'\(name)' maps to a keycode")
        }
    }

    /// Plans decode and execute on a background queue (`ActionCoordinator.perform`),
    /// and the keyboard-layout read behind a character key traps off the main
    /// thread on macOS 27: the 2026-10-28 audit's "new note in Notes" planned ⌘N
    /// and killed Velora. The wait spins the main run loop, so a main-thread hop
    /// inside the key lookup can run.
    private static func testActionKeyOffMainThread() {
        let mainCode = ActionKey.keyCode(for: "n")
        var backgroundCode: CGKeyCode?
        var step: ActionStep?
        var finished = false
        DispatchQueue.global(qos: .userInitiated).async {
            backgroundCode = ActionKey.keyCode(for: "n")
            step = try? ActionStep.decode(["do": "key", "key": "cmd+n"])
            DispatchQueue.main.async { finished = true }
        }
        expect(waitUntil(timeout: 5) { finished }, "a character key resolves off the main thread without hanging")
        expect(backgroundCode != nil && backgroundCode == mainCode,
               "a background lookup of N matches the main-thread key code")
        expect(step == .key(name: "n", mods: ["cmd"], times: 1), "a ⌘N step decodes on the action queue")
    }

    private static func testAppMatching() {
        // WhatsApp's localizedName carries a leading U+200E, so a plain == against "WhatsApp" is false.
        let running = ["Finder", "Google Chrome", "\u{200E}WhatsApp", "Messages", "Sublime Text", "Slack"]
        let matches: [(String, String?)] = [
            ("Slack", "Slack"), ("chrome", "Google Chrome"), ("WhatsApp", "\u{200E}WhatsApp"),
            ("Messages", "Messages"), ("Photoshop", nil), ("go", nil),
        ]
        expectTable("AppMatcher.bestMatch", matches) { AppMatcher.bestMatch(for: $0, in: running).map { running[$0] } }
        let contexts: [(terms: [String], texts: [String?], expected: Bool, why: String)] = [
            (["Himesh"], ["Himesh Singh (DM) - Slack"], true, "a window title satisfies a verify term"),
            (["himesh"], [nil, "Message Himesh"], true, "a focused-element label satisfies a verify term"),
            (["Himesh"], ["Priya - Slack"], false, "the wrong conversation fails verification"),
            (["Himesh"], [nil, nil], false, "unreadable context fails closed, never open"),
            // Whole words only: ask for Priya, land on Priyanka, and a `contains` test would say yes.
            (["Priya"], ["Priyanka Menon (DM) - Slack"], false,
             "a name that is a PREFIX of another person's name does not verify"),
            (["Priya"], ["Priya Menon (DM) - Slack"], true, "the actual person still verifies"),
            (["Himesh Singh"], ["Himesh Singh (DM)"], true, "a multi-word term matches a consecutive run of words"),
            (["Himesh Singh"], ["Singh Himesh"], false, "a multi-word term does not match its words out of order"),
            // Every term must match: with any-of semantics one generic term could carry a plan past the check.
            (["Himesh", "Slack"], ["Priya - Slack"], false, "one satisfied term out of two is not a verification"),
            (["Himesh", "DM"], ["Himesh Singh (DM) - Slack"], true, "all terms present verifies"),
        ]
        for row in contexts {
            expect(AppMatcher.contextMatches(row.terms, in: row.texts) == row.expected, row.why)
        }
    }

    private static func testNativeMediaAutomation() {
        let process = ActionProcessIdentity(name: "Music", bundleID: "com.apple.Music", pid: 900)
        let audioID = AudioObjectID(77)
        func audio(_ playing: Bool) -> MediaPlaybackCoordinator.Snapshot {
            MediaPlaybackCoordinator.Snapshot(
                processes: [audioID], playing: [], allPlaying: playing ? [audioID] : [],
                bundleIDs: [audioID: process.bundleID], pids: [audioID: process.pid])
        }
        func generation(_ seconds: UInt64, _ microseconds: UInt64 = 20) -> CuaProcessIdentity {
            CuaProcessIdentity(pid: pid_t(process.pid), startSeconds: seconds, startMicroseconds: microseconds)
        }
        let launched = generation(1, 1)
        func automation(
            _ provider: FakeNativeMediaProvider, current: (() -> CuaProcessIdentity)? = nil,
            read: (() -> MediaPlaybackCoordinator.Snapshot)? = nil
        ) -> NativeMediaAutomation {
            NativeMediaAutomation(
                providers: [provider], bundleForPID: { $0 == process.pid ? process.bundleID : nil },
                processIdentity: { $0 == process.pid ? (current?() ?? launched) : nil },
                read: read ?? { audio(false) }, sleep: { _ in })
        }
        func perform(_ media: NativeMediaAutomation, maySend: Bool = true) -> ActionMediaControlResult {
            media.perform(.play, target: process, maySend: { maySend })
        }

        let provider = FakeNativeMediaProvider()
        var reads = 0
        let media = automation(provider, read: { defer { reads += 1 }; return audio(reads > 0) })
        expect(perform(media) == .verified && provider.commands == [.play],
               "one target-bound native command proves exact PID playback")

        var raceGeneration = generation(10)
        let raceProvider = FakeNativeMediaProvider()
        let race = automation(raceProvider, current: { raceGeneration }, read: {
            raceGeneration = generation(11)
            return audio(true)
        })
        expect(perform(race) == .unavailable && raceProvider.commands.isEmpty,
               "a Music restart during readback cannot prove playback")
        let idleProvider = FakeNativeMediaProvider()
        expect(perform(automation(idleProvider)) == .unavailable && idleProvider.commands == [.play],
               "an intact Music target with no playable item is unavailable")
        expect(perform(automation(FakeNativeMediaProvider()), maySend: false) == .unavailable,
               "entering the background target cancels before native automation")

        let consentRequired = FakeNativeMediaProvider()
        consentRequired.permissionStatus = OSStatus(errAEEventWouldRequireUserConsent)
        let noninteractive = automation(consentRequired)
        expect(!noninteractive.supports(process), "consent-required native media offers no route")
        expect(perform(noninteractive) == .unavailable
               && consentRequired.commands.isEmpty && !consentRequired.permissionPrompts.isEmpty
               && consentRequired.permissionPrompts.allSatisfy { !$0 },
               "Action media never asks for Automation consent or sends an event")

        var setupPrompts: [Bool] = []
        var statusWasOnMain = true
        var requestWasOnMain = true
        let setup = NativeMediaAutomation(
            providers: [FakeNativeMediaProvider()], bundleForPID: { _ in nil }, processIdentity: { _ in nil },
            read: { audio(false) }, sleep: { _ in },
            musicPermission: { ask in
                setupPrompts.append(ask)
                if ask { requestWasOnMain = Thread.isMainThread } else { statusWasOnMain = Thread.isMainThread }
                return ask ? [noErr, noErr] : [OSStatus(errAEEventWouldRequireUserConsent)]
            })
        var status: NativeMediaPermission?
        var statusOnMain = false
        setup.readMusicPermission { status = $0; statusOnMain = Thread.isMainThread }
        waitUntil { status != nil }
        expect(status == .needsConsent && setupPrompts == [false] && !statusWasOnMain && statusOnMain,
               "Music permission status probes off-main and returns on main")
        var granted: NativeMediaPermission?
        var grantedOnMain = false
        setup.requestMusicPermission { granted = $0; grantedOnMain = Thread.isMainThread }
        waitUntil { granted != nil }
        expect(granted == .allowed && setupPrompts == [false, true] && !requestWasOnMain && grantedOnMain,
               "explicit Music consent runs off-main and returns on main")
    }

    private static func testActionBrowserConsentBoundary() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.velora.action-browser.\(UUID().uuidString)"))
        var permissionPrompts: [Bool] = []
        let host = SystemActionHost(
            inserter: TextInserter(pasteboard: pasteboard),
            browserPageOverride: { askUserIfNeeded in
                permissionPrompts.append(askUserIfNeeded)
                return BrowserPageCache.Entry(
                    url: URL(string: "https://example.com/action"), title: "Action Browser", at: Date())
            })
        expect(host.frontmostWindowTitle() == "Action Browser"
               && host.frontmostPageURL() == "https://example.com/action",
               "Action browser observation keeps available context")
        expect(permissionPrompts == [false, false],
               "Action browser observation never requests Automation consent")
    }

}

// MARK: - Background action routing (Cua Driver)

/// Scripted driver daemon. Responses are queued per tool; the call log keeps
/// tool + arguments so tests can assert what would have reached the daemon.
final class FakeCuaTransport: CuaTransport {
    private(set) var calls: [(tool: String, arguments: [String: Any])] = []
    var onCall: ((String) -> Void)?
    /// Constant response per tool, unless a queued response exists.
    var responses: [String: [String: Any]] = [:]
    /// One-shot responses consumed before `responses`.
    var queued: [String: [[String: Any]]] = [:]
    /// Tools that fail at the transport layer.
    var failing: Set<String> = []
    /// Most host tests model a healthy driver, which mints every snapshot ID
    /// once. Replay tests disable this and supply exact IDs themselves.
    var freshWindowSnapshots = false
    private var snapshotSequence = 0

    func call(_ tool: String, arguments: [String: Any],
              timeout: TimeInterval) -> Result<[String: Any], CuaDriverError> {
        calls.append((tool, arguments))
        onCall?(tool)
        if failing.contains(tool) { return .failure(.notRunning) }
        if var queue = queued[tool], !queue.isEmpty {
            let response = queue.removeFirst()
            queued[tool] = queue
            return .success(freshened(response, for: tool))
        }
        if let response = responses[tool] { return .success(freshened(response, for: tool)) }
        return .failure(.daemonError("unscripted tool \(tool)"))
    }

    func callCount(_ tool: String) -> Int { calls.filter { $0.tool == tool }.count }

    private func freshened(_ response: [String: Any], for tool: String) -> [String: Any] {
        guard freshWindowSnapshots, tool == "get_window_state" else { return response }
        snapshotSequence += 1
        var result = response
        result["snapshot_id"] = String(format: "fixture-%08d", snapshotSequence)
        return result
    }
}

final class FakeCuaChild: CuaChildProcess {
    let processIdentifier: pid_t
    var isRunning = false
    var hasLivenessChannel = true
    var staysAliveOnTerminate = false
    var forceSucceeds = true
    var onForce: (() -> Void)?
    private(set) var runCount = 0
    private(set) var terminateCount = 0
    private(set) var forceCount = 0
    private(set) var events: [String] = []

    init(processIdentifier: pid_t) { self.processIdentifier = processIdentifier }

    func run() throws {
        runCount += 1
        isRunning = true
        events.append("run")
    }

    func closeLiveness() {
        guard hasLivenessChannel else { return }
        hasLivenessChannel = false
        events.append("close_liveness")
    }

    func terminate() {
        terminateCount += 1
        events.append("terminate")
        if !staysAliveOnTerminate { isRunning = false }
    }

    func forceTerminate() -> Bool {
        forceCount += 1
        events.append("force")
        onForce?()
        if forceSucceeds { isRunning = false }
        return forceSucceeds
    }
}

final class HealthyCuaTransport: CuaTransport {
    func call(_ tool: String, arguments: [String: Any],
              timeout: TimeInterval) -> Result<[String: Any], CuaDriverError> {
        .success(["accessibility": true])
    }
}

/// Blocks its first call until `release` is signalled, so a test can act while a start is in flight.
final class BlockingCuaTransport: CuaTransport {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let result: Result<[String: Any], CuaDriverError>
    private let lock = NSLock()
    private var calls = 0

    init(result: Result<[String: Any], CuaDriverError>) { self.result = result }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func call(_ tool: String, arguments: [String: Any],
              timeout: TimeInterval) -> Result<[String: Any], CuaDriverError> {
        lock.lock()
        calls += 1
        let isFirstCall = calls == 1
        lock.unlock()
        if isFirstCall {
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
        }
        return result
    }
}

extension Selftest {

    static func testBackgroundActions() {
        UserInputActivity.setReliable(true)
        let selectionLease = UserInputActivity.snapshot()
        UserInputActivity.noteWindow(91, at: UserInputActivity.mark())
        UserInputActivity.noteProcess(902, at: UserInputActivity.mark())
        expect(UserInputActivity.selectedWindow(after: selectionLease) == nil,
               "later process input invalidates an older selected window")
        let unknownLease = UserInputActivity.snapshot()
        UserInputActivity.noteWindow(92, at: UserInputActivity.mark())
        UserInputActivity.mark()
        expect(UserInputActivity.selectedWindow(after: unknownLease) == nil,
               "unattributed input invalidates an older selected window")
        testPrivateCuaLifecycle()
        testCuaEndpointOwnership()
        testCuaSocketRefusesAnImpostor()
        testCuaProtocolFraming()
        testCuaWindowActivation()
        testCuaWindowPick()
        testActionResultHandoff()
        testCuaSnapshotParsing()
        testBackgroundActionGate()
        testBackgroundWebHandoff()
        testBrowserResolution()
        testYouTubeSkill()
        testWindowlessRouting()
        testRoutedMediaControl()
        testPoisonedNativeReady()
        testNativeBackgroundRouting()
    }

    /// Binds a 0600 Unix socket at `path`, which must fit `sun_path` (104 bytes, so it lives in /tmp).
    private static func cuaBindSocket(at path: String) -> Int32? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            path.withCString { source -> Bool in
                guard strlen(source) < MemoryLayout.size(ofValue: pointer.pointee) else { return false }
                _ = memcpy(pointer, source, strlen(source) + 1)
                return true
            }
        }
        guard fits else { close(descriptor); return nil }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0 else { close(descriptor); return nil }
        return descriptor
    }

    private static func testCuaEndpointOwnership() {
        let path = "/tmp/velora-cua-owner-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let first = cuaBindSocket(at: path), let firstIdentity = CuaEndpoint.identity(at: path)
        else { expect(false, "a private Unix endpoint can be captured"); return }
        defer { close(first) }
        expect(unlink(path) == 0, "the first endpoint can be unlinked")
        guard let replacement = cuaBindSocket(at: path),
              let replacementIdentity = CuaEndpoint.identity(at: path)
        else { expect(false, "a replacement Unix endpoint can be captured"); return }
        defer { close(replacement) }
        expect(firstIdentity != replacementIdentity,
               "a replacement endpoint has a different device/inode identity")
        CuaEndpoint.removeOwned(at: path, identity: firstIdentity)
        expect(CuaEndpoint.identity(at: path) == replacementIdentity,
               "cleanup leaves a replacement endpoint untouched")
        CuaEndpoint.removeOwned(at: path, identity: replacementIdentity)
        expect(CuaEndpoint.identity(at: path) == nil, "cleanup unlinks the exact captured 0600 socket")
    }

    /// An installed, trusted driver with one free socket path whose launches all return `child`.
    private static func cuaRuntime(
        _ path: String, _ child: FakeCuaChild, endpoint: CuaEndpointIdentity?,
        socketExists: @escaping (String) -> Bool = { _ in false },
        removeSocket: @escaping (String, CuaEndpointIdentity) -> Void = { _, _ in }
    ) -> CuaDaemonRuntime {
        CuaDaemonRuntime(
            driverInstalled: { true }, signatureIsTrusted: { true }, bundleIdentifier: { nil },
            environment: { [:] }, makeSocketPath: { path }, socketExists: socketExists,
            endpointIdentity: { _ in endpoint }, makeProcess: { _ in child }, removeSocket: removeSocket,
            wait: { _ in })
    }

    /// Two `ensureRunning` calls, the second made while the first is blocked in its health check.
    /// Returns both results once the first is released, or nil if they never finish.
    private static func cuaConcurrentEnsure(
        _ controller: CuaDaemonController, _ transport: BlockingCuaTransport
    ) -> [Bool]? {
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [Bool] = []
        for caller in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                let result = controller.ensureRunning(transport: transport)
                lock.lock()
                results.append(result)
                lock.unlock()
                group.leave()
            }
            if caller == 0 { _ = transport.entered.wait(timeout: .now() + 2) }
        }
        // Nothing observable marks the second caller joining the start in flight; give it a moment.
        Thread.sleep(forTimeInterval: 0.05)
        transport.release.signal()
        guard group.wait(timeout: .now() + 2) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return results
    }

    /// Runs `work` on a background queue; the returned semaphore signals when it has finished.
    private static func cuaInBackground(_ work: @escaping () -> Void) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            work()
            done.signal()
        }
        return done
    }

    private static func testPrivateCuaLifecycle() {
        let root = "/tmp/velora-cua-test-\(UUID().uuidString.prefix(8))"
        let collisionPath = root + "-external.sock"
        let privatePath = root + "-owned.sock"
        FileManager.default.createFile(atPath: collisionPath, contents: Data())
        defer {
            for path in [privatePath, collisionPath, root + "-retry.sock", root + "-unready.sock"] {
                try? FileManager.default.removeItem(atPath: path)
            }
        }

        let child = FakeCuaChild(processIdentifier: 4242)
        child.staysAliveOnTerminate = true
        var launch: CuaDaemonLaunch?
        var removed: [String] = []
        var socketCandidates = [collisionPath, privatePath]
        let runtime = CuaDaemonRuntime(
            driverInstalled: { true }, signatureIsTrusted: { true },
            bundleIdentifier: { "com.sushil.velora" },
            environment: { ["PATH": "/usr/bin", "CUA_DRIVER_RS_TELEMETRY_ENABLED": "true"] },
            makeSocketPath: { socketCandidates.removeFirst() },
            socketExists: { FileManager.default.fileExists(atPath: $0) },
            endpointIdentity: { _ in CuaEndpointIdentity(device: 1, inode: 11) },
            makeProcess: { config in launch = config; return child },
            removeSocket: { path, _ in
                removed.append(path)
                try? FileManager.default.removeItem(atPath: path)
            },
            wait: { _ in })
        let controller = CuaDaemonController(runtime: runtime)
        let socket = CuaSocketTransport(socketIdentityProvider: { controller.transportSocketIdentity })
        expect(socket.resolvedSocketPath == nil, "the transport has no shared/global fallback")

        let transport = FakeCuaTransport()
        transport.responses["check_permissions"] = ["accessibility": true]
        expect(controller.ensureRunning(transport: transport), "a healthy owned child becomes available")
        expect(controller.ensureRunning(transport: transport) && child.runCount == 1,
               "a duplicate ensure reuses the owned child instead of spawning")
        FileManager.default.createFile(atPath: privatePath, contents: Data())
        expect(socket.resolvedSocketPath == privatePath,
               "the transport resolves the active private socket dynamically")
        expect(socket.resolvedSocketIdentity?.ownedPID == 4242
               && controller.activeSocketIdentity?.ownedPID == 4242,
               "the private socket is bound to the exact owned child pid")
        expect(launch?.arguments == [
            "serve", "--embedded", "--parent-liveness-stdio", "--no-permissions-gate",
            "--socket", privatePath, "--host-bundle-id", "com.sushil.velora",
            "--permission-mode", "standard", "--no-overlay",
        ] && launch?.socketPath == privatePath && launch?.executableURL.path == CuaDriver.appBinaryPath,
               "the owned child uses the exact embedded private-socket launch")
        expect(child.hasLivenessChannel, "the child retains a dedicated parent-liveness writer")
        let pipeProbe = CuaDaemonRuntime.production.makeProcess(CuaDaemonLaunch(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:],
            socketPath: privatePath))
        expect(pipeProbe.hasLivenessChannel, "the production child owns a non-null stdin liveness pipe")
        pipeProbe.closeLiveness()
        let environment = launch?.environment ?? [:]
        expect(environment["CUA_DRIVER_EMBEDDED"] == "1"
               && environment["CUA_DRIVER_HOST_BUNDLE_ID"] == "com.sushil.velora"
               && environment["CUA_DRIVER_RS_TELEMETRY_ENABLED"] == "false"
               && environment["CUA_DRIVER_RS_UPDATE_CHECK"] == "false" && environment["PATH"] == "/usr/bin",
               "the child disables telemetry and updates while preserving its environment")
        let hostile = CuaDriver.safeEnvironment(from: [
            "PATH": "/usr/bin", "LC_ALL": "en_US.UTF-8",
            "CUA_DRIVER_MCP_HTTP_TOKEN": "steal", "CUA_DRIVER_MCP_HTTP_PORT": "9999",
            "CUA_DRIVER_PERMISSION_MODE": "unrestricted", "CUA_DRIVER_DANGEROUSLY_BYPASS_APPROVALS": "1",
            "CUA_DRIVER_POLICY_FILE": "/tmp/forged", "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "LD_PRELOAD": "/tmp/evil.so", "NODE_OPTIONS": "--require evil",
        ], bundleID: "com.sushil.velora", hostPID: 99)
        expect(hostile["PATH"] == "/usr/bin" && hostile["LC_ALL"] == "en_US.UTF-8"
               && hostile["CUA_DRIVER_EMBEDDED_HOST_PID"] == "99"
               && hostile["CUA_DRIVER_PERMISSION_MODE"] == nil && hostile["CUA_DRIVER_MCP_HTTP_TOKEN"] == nil
               && hostile["CUA_DRIVER_MCP_HTTP_PORT"] == nil && hostile["DYLD_INSERT_LIBRARIES"] == nil
               && hostile["LD_PRELOAD"] == nil && hostile["NODE_OPTIONS"] == nil,
               "embedded launch drops ambient authority and injection variables")
        expect(CuaDriver.safeEnvironment(
                from: ["path": "/tmp/untrusted"], bundleID: "com.sushil.velora", hostPID: 99)["PATH"] == nil,
               "embedded launch allowlists canonical environment names only")
        if let processIdentity = CuaProcessIdentity.capture(pid: getpid()) {
            let forged = CuaProcessIdentity(
                pid: processIdentity.pid, startSeconds: processIdentity.startSeconds + 1,
                startMicroseconds: processIdentity.startMicroseconds)
            expect(processIdentity.isCurrent && !forged.isCurrent,
                   "force-kill identity includes the process start generation")
        } else { expect(false, "the process generation can be captured") }
        expect(privatePath.hasPrefix("/tmp/") && CuaDriver.socketPathFits(privatePath),
               "the owned socket is a short absolute path under /tmp")

        controller.stopOwned()
        expect(child.events.suffix(3) == ["close_liveness", "terminate", "force"] && child.forceCount == 1,
               "cleanup closes parent liveness before bounded escalation")
        expect(controller.activeSocketPath == nil && socket.resolvedSocketPath == nil,
               "cleanup resets the dynamic socket path")
        expect(removed == [privatePath] && !FileManager.default.fileExists(atPath: privatePath),
               "cleanup removes only the explicit private socket after exit")
        expect(FileManager.default.fileExists(atPath: collisionPath),
               "an occupied external socket is skipped and untouched")
        controller.stopOwned()
        expect(child.terminateCount == 1 && removed == [privatePath], "owned-child cleanup is idempotent")

        let concurrentChild = FakeCuaChild(processIdentifier: 4444)
        let concurrent = CuaDaemonController(runtime: cuaRuntime(
            root + "-concurrent.sock", concurrentChild, endpoint: CuaEndpointIdentity(device: 2, inode: 22)))
        expect(cuaConcurrentEnsure(concurrent, BlockingCuaTransport(result: .success(["accessibility": true])))
               == [true, true] && concurrentChild.runCount == 1,
               "concurrent ensure calls share one successful owned start")
        concurrentChild.isRunning = false
        expect(concurrent.activeSocketIdentity == nil,
               "an unexpected child exit immediately disables its identity")
        expect(concurrent.ensureRunning(transport: HealthyCuaTransport()) && concurrentChild.runCount == 2,
               "a dead child is replaced by one new authenticated generation")
        concurrent.stopOwned()

        let failedChild = FakeCuaChild(processIdentifier: 4488)
        let failed = CuaDaemonController(runtime: cuaRuntime(
            root + "-concurrent-failure.sock", failedChild,
            endpoint: CuaEndpointIdentity(device: 5, inode: 55)))
        expect(cuaConcurrentEnsure(failed, BlockingCuaTransport(result: .success(["accessibility": false])))
               == [false, false] && failedChild.runCount == 1 && !failedChild.isRunning
               && failed.activeSocketIdentity == nil && failed.transportSocketIdentity == nil,
               "concurrent failed starts share one joined child and result")

        let cancelChild = FakeCuaChild(processIdentifier: 4499)
        let cancel = CuaDaemonController(runtime: cuaRuntime(
            root + "-cancel-start.sock", cancelChild, endpoint: CuaEndpointIdentity(device: 6, inode: 66)))
        let cancelTransport = BlockingCuaTransport(result: .success(["accessibility": false]))
        var startResult = true
        let startDone = cuaInBackground { startResult = cancel.ensureRunning(transport: cancelTransport) }
        _ = cancelTransport.entered.wait(timeout: .now() + 2)
        let stopDone = cuaInBackground { cancel.stopOwned() }
        // stopOwned disables the connection before it waits for the start to unwind.
        waitUntil { cancel.transportSocketIdentity == nil }
        cancelTransport.release.signal()
        expect(startDone.wait(timeout: .now() + 2) == .success && stopDone.wait(timeout: .now() + 2) == .success
               && !startResult && cancelTransport.callCount == 1 && !cancelChild.isRunning
               && cancel.activeSocketIdentity == nil && cancel.transportSocketIdentity == nil,
               "stop during startup cancels health retries and joins the child")

        let joinChild = FakeCuaChild(processIdentifier: 4545)
        joinChild.staysAliveOnTerminate = true
        let forceEntered = DispatchSemaphore(value: 0)
        let releaseForce = DispatchSemaphore(value: 0)
        joinChild.onForce = {
            forceEntered.signal()
            _ = releaseForce.wait(timeout: .now() + 2)
        }
        let join = CuaDaemonController(runtime: cuaRuntime(
            root + "-join.sock", joinChild, endpoint: CuaEndpointIdentity(device: 4, inode: 44)))
        expect(join.ensureRunning(transport: HealthyCuaTransport()), "the joined-stop fixture starts")
        let firstStopDone = cuaInBackground { join.stopOwned() }
        _ = forceEntered.wait(timeout: .now() + 2)
        let secondStopDone = cuaInBackground { join.stopOwned() }
        expect(secondStopDone.wait(timeout: .now() + 0.05) == .timedOut,
               "a concurrent stop joins the in-progress child shutdown")
        releaseForce.signal()
        expect(firstStopDone.wait(timeout: .now() + 2) == .success
               && secondStopDone.wait(timeout: .now() + 2) == .success && joinChild.terminateCount == 1,
               "joined callers return only after the owned child is stopped")

        let retryPath = root + "-retry.sock"
        let retryChild = FakeCuaChild(processIdentifier: 4343)
        retryChild.staysAliveOnTerminate = true
        retryChild.forceSucceeds = false
        var retryRemoved: [String] = []
        let retry = CuaDaemonController(runtime: cuaRuntime(
            retryPath, retryChild, endpoint: CuaEndpointIdentity(device: 3, inode: 33),
            socketExists: { FileManager.default.fileExists(atPath: $0) },
            removeSocket: { path, _ in
                retryRemoved.append(path)
                try? FileManager.default.removeItem(atPath: path)
            }))
        expect(retry.ensureRunning(transport: transport), "the retry fixture starts an owned child")
        FileManager.default.createFile(atPath: retryPath, contents: Data())
        retry.stopOwned()
        expect(retryChild.isRunning && retryRemoved.isEmpty && retry.activeSocketPath == nil,
               "a failed exact-pid stop disables access but retains ownership")
        retryChild.forceSucceeds = true
        retry.stopOwned()
        expect(!retryChild.isRunning && retryChild.terminateCount == 2 && retryRemoved == [retryPath],
               "a later cleanup retries the retained child and socket")

        let unreadyPath = root + "-unready.sock"
        let unreadyChild = FakeCuaChild(processIdentifier: 4646)
        var unreadyRemoved = false
        let unready = CuaDaemonController(runtime: cuaRuntime(
            unreadyPath, unreadyChild, endpoint: nil, removeSocket: { _, _ in unreadyRemoved = true }))
        expect(!unready.ensureRunning(transport: HealthyCuaTransport()),
               "readiness refuses without an authenticated 0600 endpoint")
        expect(!unreadyChild.isRunning && unready.activeSocketIdentity == nil
               && unready.transportSocketIdentity == nil,
               "failed readiness synchronously joins its owned child")
        FileManager.default.createFile(atPath: unreadyPath, contents: Data())
        expect(!unreadyRemoved && FileManager.default.fileExists(atPath: unreadyPath),
               "an unauthenticated endpoint path is never deleted")

        let trustedGeneration = CuaProcessIdentity(pid: 777, startSeconds: 10, startMicroseconds: 20)
        var trustCache = CuaPeerTrustCache()
        trustCache.insert(trustedGeneration)
        expect(trustCache.contains(trustedGeneration)
               && !trustCache.contains(CuaProcessIdentity(pid: 777, startSeconds: 11, startMicroseconds: 20)),
               "peer trust cache misses a recycled pid generation")
    }

    /// The planner learns what an action already wrote only from the executed trace. A bare character count
    /// let a small planner retype the same chunk until the turn budget ran out (observed live, 2026-08-23),
    /// so the trace quotes the text, bounded to survive the engine's 140-code-point clip.
    private static func testCuaSocketRefusesAnImpostor() {
        var peers = [Int32](repeating: -1, count: 2)
        if socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0 {
            expect(!CuaDriver.peerIsTrusted(fd: peers[0], expectedPID: getpid() + 1),
                   "a peer outside the owned pid is rejected")
            close(peers[0])
            close(peers[1])
        } else { expect(false, "the owned-pid peer fixture can be created") }
        let path = "/tmp/velora-cua-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let listener = cuaBindSocket(at: path)
        else { expect(false, "the impostor socket can be bound"); return }
        defer { close(listener) }
        guard listen(listener, 4) == 0 else { expect(false, "the impostor socket listens"); return }
        // Accept in the background so connect() completes; the impostor never replies, because nothing
        // should ever be written to it.
        var acceptedBytes = -1
        let accepted = cuaInBackground {
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 256)
            acceptedBytes = read(peer, &buffer, buffer.count)
            close(peer)
        }
        if case .failure(.notRunning) = CuaSocketTransport(socketPath: path)
            .call("check_permissions", arguments: [:], timeout: 2) {
        } else { expect(false, "an unverified socket peer is refused") }
        _ = accepted.wait(timeout: .now() + 3)
        expect(acceptedBytes <= 0, "nothing is written to a peer that failed the signature check")
    }

    private static func testCuaProtocolFraming() {
        func parse(_ json: String) -> Result<[String: Any], CuaDriverError> {
            CuaDriver.parseResponse(Data(json.utf8))
        }
        if case .success(let payload) = parse("""
            {"ok":true,"result":{"content":[{"type":"text","text":"x"}],"structuredContent":{"width":100}}}
            """) {
            expect((payload["width"] as? Int) == 100, "driver responses unwrap to structuredContent")
        } else { expect(false, "a well-formed ok response parses") }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"\(png)\"}"
        func visual(_ images: String) -> String {
            #"{"ok":true,"result":{"content":["# + images
                + #"],"structuredContent":{"pid":500,"window_id":9}}}"#
        }
        if case .success(let payload) = parse(visual(image)) {
            expect(CuaVisualEvidence.pngData(from: payload) != nil,
                   "one bounded PNG survives the driver trust boundary")
        } else { expect(false, "one valid screenshot response parses") }
        if case .failure(.malformedResponse) = parse(visual(image + "," + image)) {
        } else { expect(false, "ambiguous screenshot responses fail closed") }
        if case .failure(.daemonError(let message)) = parse("{\"ok\":false,\"error\":\"no such tool\"}") {
            expect(message == "no such tool", "daemon errors carry their message")
        } else { expect(false, "an ok:false response is a daemonError") }
        if case .failure(.malformedResponse) = parse("not json") {
        } else { expect(false, "garbage bytes are malformedResponse, never a crash") }
        // A tool error arrives inside a successful envelope. Reading it as an empty success hid a wrong
        // argument key for a whole round: every window snapshot looked like "fine, nothing in it".
        if case .failure(.daemonError(let message)) = parse("""
            {"ok":true,"result":{"isError":true,
             "content":[{"type":"text","text":"Missing required integer field: pid"}]}}
            """) {
            expect(message.contains("Missing required integer field"),
                   "a tool error is surfaced verbatim, not swallowed")
        } else { expect(false, "isError inside ok:true is a failure, never an empty success") }
        // A refusal arrives the same way with a structured reason (captured live: press_key off-Space).
        if case .failure(.daemonError(let message)) = parse("""
            {"ok":true,"result":{"isError":true,"content":[{"type":"text","text":"background input refused"}],
             "structuredContent":{"code":"off_space_or_ax_unresolved","effect":"refused"}}}
            """) {
            expect(message == "off_space_or_ax_unresolved",
                   "a refusal reports its CODE — that says what to do next, the prose does not")
        } else { expect(false, "a refusal is a failure") }
        if case .success(let payload) = parse("""
            {"ok":true,"result":{"isError":true,"content":[{"type":"text","text":"exact window unverified"}],
             "structuredContent":{"status":"partial","code":"bring_to_front_exact_window_unverified",
              "pid":500,"window_id":9,"activated":false,"request_accepted":true,"process_activated":true}}}
            """) {
            expect(payload["_velora_tool_error"] as? Bool == true,
                   "the exact presentation partial preserves structured proof")
        } else { expect(false, "the exact presentation partial remains inspectable") }

        guard let request = CuaDriver.encodeRequest(tool: "click", arguments: ["pid": 7])
        else { expect(false, "requests encode"); return }
        expect(request.last == 0x0A, "requests are newline-terminated")
        let decoded = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any]
        expect((decoded?["method"] as? String) == "call" && (decoded?["name"] as? String) == "click",
               "requests use the daemon's {method:call,name,args} shape")
        // Verified live against driver 0.21.0: `arguments`, `input` and `params` are silently ignored, and
        // the tool then fails for missing required fields.
        expect((decoded?["args"] as? [String: Any])?["pid"] as? Int == 7,
               "tool parameters travel under `args` — the one key the daemon actually reads")
    }

    private static func testCuaWindowActivation() {
        let activation: [String: Any] = [
            "status": "activated", "code": "bring_to_front_exact_window_verified", "activated": true,
            "request_accepted": true, "process_activated": true, "pid": 500, "window_id": 9,
            "exact_window_effect": [
                "verified": true, "focused": true, "frontmost_ordinary": true, "target_visible_ordinary": true,
            ],
            "observed": [
                "frontmost_pid": 500, "workspace_frontmost_pid": 500, "front_process_matches_target": true,
                "focused_window_id": 9, "frontmost_ordinary_window_id": 9,
            ],
        ]
        expect(CuaWindowActivation.matches(activation, pid: 500, windowID: 9),
               "an exact Cua activation proves the requested PID and window")
        expect(!CuaWindowActivation.matches(activation, pid: 500, windowID: 10),
               "an activation for another window cannot open an Action target")
    }

    private static func testCuaWindowPick() {
        func window(_ pid: Int, _ id: Int, layer: Int = 0, z: Int?, width: Double = 900, height: Double = 700,
                    title: String? = nil, current: Bool? = nil) -> [String: Any] {
            var raw: [String: Any] = [
                "pid": pid, "window_id": id, "layer": layer, "z_index": z ?? NSNull(),
                "bounds": ["width": width, "height": height],
            ]
            if let title { raw["title"] = title }
            if let current {
                raw["on_current_space"] = current
                raw["is_on_screen"] = current
            }
            return raw
        }
        let windows = [
            // Bigger, but further back: size is not what "the window" means.
            window(9, 1, z: 100, width: 1400, height: 900, title: "Back"),
            window(9, 2, z: 400, width: 700, height: 500, title: "Front"),
            // Shapes observed live on TextEdit: full-width 30px menu-bar strips and a 64px save-panel
            // accessory view pass any area-only filter, and both sit ABOVE the document in z-order.
            window(9, 3, z: 900, width: 3360, height: 30),
            window(9, 6, z: 950, width: 724, height: 64, title: "Save Panel Accessory View"),
            window(8, 4, z: 999, width: 2000, height: 2000),
            window(9, 5, layer: 3, z: 999, width: 2000, height: 2000),
        ]
        let pick = CuaWindowPick.choose(windows, pid: 9, command: "type into Front")
        expect(pick?.id == 2 && pick?.title == "Front",
               "the immutable command selects one specifically named window")
        var placeholder = window(9, 24, z: 4, width: 500, height: 500)
        placeholder["is_on_screen"] = false
        placeholder["on_current_space"] = NSNull()
        placeholder["current_space_id"] = NSNull()
        placeholder["space_ids"] = NSNull()
        let front = window(9, 31, z: 20, title: "Front", current: true)
        let back = window(9, 32, z: 10, title: "Back", current: true)
        var tiedFront = front
        tiedFront["window_id"] = 34
        let offSpace = window(9, 22, z: 2, title: "Elsewhere", current: false)
        let picks: [(String, [[String: Any]], Int, String, Int?)] = [
            ("multiple unmatched windows refuse instead of guessing by z-order", windows, 9, "type hello", nil),
            ("typed content cannot accidentally name a sibling window", windows, 9, "type Front into Notes",
             nil),
            ("a hallucinated window title grants no target", windows, 9, "type into Missing.txt", nil),
            ("one shared title word is not a specific window phrase",
             [window(9, 11, z: 1, title: "Target Project.txt"),
              window(9, 12, z: 2, title: "Target Archive.txt")], 9, "edit Target", nil),
            ("an off-screen window is still drivable", [window(9, 1, z: 5, title: "Doc")], 9, "", 1),
            ("no window for the pid means no pick", windows, 77, "", nil),
            ("with only chrome-sized windows the pick refuses, never guesses",
             [window(9, 3, z: 9, width: 3360, height: 30),
              window(9, 6, z: 10, width: 724, height: 64, title: "Accessory")], 9, "", nil),
            ("an exact command title selects the document, not its untitled overlay",
             [window(9, 1, z: 10, title: "Doc"), window(9, 2, z: 800)], 9, "edit Doc", 1),
            ("one titled candidate does not need reported Space ownership",
             [window(9, 7, z: nil, title: "Only")], 9, "", 7),
            ("multiple unnamed candidates refuse regardless of z-order",
             [window(9, 7, z: nil, title: "First"), window(9, 8, z: 8, title: "Second")], 9, "edit neither",
             nil),
            ("one current-Space sibling is the unambiguous default",
             [window(9, 21, z: 1, title: "Current", current: true), offSpace], 9, "", 21),
            ("an unknown-Space placeholder cannot hide one grounded window",
             [window(9, 23, z: 3, title: "Real document", current: false), placeholder], 9, "", 23),
            ("one highest current-Space on-screen window is the default", [back, front], 9, "", 31),
            ("missing z-order keeps current-Space siblings ambiguous",
             [front, window(9, 33, z: nil, title: "Unknown", current: true)], 9, "", nil),
            ("tied current-Space z-order refuses instead of guessing", [front, tiedFront], 9, "", nil),
            ("off-Space siblings cannot become the default",
             [offSpace, window(9, 32, z: 10, title: "Back", current: false)], 9, "", nil),
            ("identical matching titles refuse as ambiguous",
             [window(9, 7, z: 8, title: "Probe.txt"), window(9, 8, z: 8, title: "Probe.txt")], 9,
             "edit Probe.txt", nil),
        ]
        for (label, list, pid, command, id) in picks {
            expectEqual(CuaWindowPick.choose(list, pid: pid, command: command)?.id, id, label)
        }
    }

    private static func testActionResultHandoff() {
        let exact = ActionResultHandoff.Observation(pid: 500, bundleID: "com.apple.Notes", windowID: 9)
        let sibling = ActionResultHandoff.Observation(pid: 500, bundleID: "com.apple.Notes", windowID: 10)
        // Leaves `processIsCurrent` at its production default; only the restart case below overrides it.
        func handoff(
            activate: () -> Bool, observe: () -> ActionResultHandoff.Observation?,
            input: () -> UInt64 = { 1 }, sleep: (Int) -> Void = { _ in }
        ) -> Bool {
            ActionResultHandoff.open(
                pid: 500, bundleID: "com.apple.Notes", windowID: 9, generation: 1,
                activateStrict: activate, observe: observe, inputGeneration: input, sleep: sleep)
        }

        var observations = 0
        var sleeps = 0
        let reopened = handoff(activate: { false }, observe: {
            observations += 1
            return observations < 3 ? nil : exact
        }, sleep: { _ in sleeps += 1 })
        expect(!reopened && sleeps == 0, "a strict miss never reopens an ambiguous sibling process")
        expect(!handoff(activate: { false }, observe: { sibling }),
               "a reopen that exposes a sibling window refuses")

        var generation: UInt64 = 1
        var abortReads = 0
        let interrupted = handoff(activate: { generation &+= 1; return false },
                               observe: { abortReads += 1; return nil }, input: { generation })
        expect(!interrupted && abortReads == 0, "new user input aborts after strict activation")

        var strictCalls = 0
        let localExact = handoff(activate: { strictCalls += 1; return false }, observe: { exact })
        expect(localExact && strictCalls == 1, "local exact visibility succeeds after a partial Cua reply")

        var staleStrictCalls = 0
        let preDispatch = handoff(
            activate: { staleStrictCalls += 1; return false }, observe: { exact }, input: { 2 })
        expect(!preDispatch && staleStrictCalls == 0,
               "input after the card click aborts before queued activation")

        var refusalReads = 0
        let strictRefused = handoff(activate: { false }, observe: { refusalReads += 1; return nil })
        expect(!strictRefused && refusalReads == 1, "an unvalidated strict activation is never accepted")

        var timeoutReads = 0
        var timeoutSleeps = 0
        let timedOut = handoff(activate: { true }, observe: { timeoutReads += 1; return nil },
                            sleep: { _ in timeoutSleeps += 1 })
        expect(!timedOut && timeoutReads == ActionResultHandoff.maximumPolls + 1
               && timeoutSleeps == ActionResultHandoff.maximumPolls - 1,
               "the exact-window poll stops at its fixed bound")

        var pollGeneration: UInt64 = 1
        expect(!handoff(activate: { true }, observe: { nil }, input: { pollGeneration },
                     sleep: { _ in pollGeneration &+= 1 }),
               "input during exact-window polling aborts the handoff")
        var finalGeneration: UInt64 = 1
        expect(!handoff(activate: { true }, observe: { finalGeneration &+= 1; return exact },
                        input: { finalGeneration }), "input during the final exact read prevents success")
        var processCurrent = true
        expect(!ActionResultHandoff.open(
                pid: 500, bundleID: "com.apple.Notes", windowID: 9, generation: 1,
                processIsCurrent: { processCurrent }, activateStrict: { processCurrent = false; return true },
                observe: { exact }, inputGeneration: { 1 }, sleep: { _ in }),
               "a restarted target cannot satisfy the completion-card handoff")
    }

    private static func testCuaSnapshotParsing() {
        // The real driver's reply shape, captured live from TextEdit.
        let snapshot = CuaSnapshot.parse([
            "snapshot_id": "s00000004", "degraded": false, "elements_complete": false,
            "element_count": 2, "total_element_count": 2,
            "elements": [
                ["element_index": 0, "role": "AXWindow", "label": "bgtype.txt", "element_token": "s00000004:0"],
                ["element_index": 1, "role": "AXTextArea", "label": "seed line", "value": "seed line",
                 "parent_index": 0, "element_token": "s00000004:1", "depth": 3,
                 "frame": ["x": 10.0, "y": 20.0, "w": 300.0, "h": 40.0], "enabled": true, "selected": true],
                ["element_index": 2, "role": "AXButton", "enabled": true, "parent_index": 0,
                 "element_token": "s00000004:2", "in_web_content": true],
            ],
        ])
        expect(snapshot.id == "s00000004" && !snapshot.degraded && snapshot.elements.count == 3,
               "snapshots parse id, degraded, and elements")
        expect(snapshot.elements[1].depth == 3
               && snapshot.elements[1].frame == CGRect(x: 10, y: 20, width: 300, height: 40)
               && snapshot.elements[1].selected && snapshot.elements[2].inWebContent,
               "Cua structured identity and state fields survive parsing")
        expect(!snapshot.hasEditableTextElement, "a partial tree cannot prove a unique text target")
        let degraded = CuaSnapshot.parse([
            "degraded": true, "degraded_reason": "ax_window_unresolved", "elements": [],
        ])
        expect(degraded.degraded && degraded.degradedReason == "ax_window_unresolved"
               && !degraded.hasEditableTextElement,
               "a degraded snapshot retains its exact reason and no capability")
        expect(CuaSnapshot.parse(["status": "refused", "refusal": ["code": "window_id_not_found"]]).degraded,
               "a refused snapshot reads as degraded, never as an empty window")
        // A truncated walk can MANUFACTURE uniqueness: one of two text areas cut off looks unambiguous.
        let truncated = CuaSnapshot.parse([
            "elements_complete": false, "element_count": 1, "total_element_count": 900,
            "elements": [["element_index": 0, "role": "AXTextArea", "element_token": "s:0"]],
        ])
        expect(!truncated.complete && truncated.primaryTextElement == nil,
               "a truncated tree can manufacture uniqueness — refuse it")
        // Matching counts do not prove the driver walked the whole AX tree; only its explicit flag can.
        let wholeTree = CuaSnapshot.parse([
            "elements_complete": false, "element_count": 2, "total_element_count": 2,
            "elements": [
                ["element_index": 0, "role": "AXWindow", "element_token": "s:0"],
                ["element_index": 1, "role": "AXTextArea", "value": "", "parent_index": 0,
                 "element_token": "s:1", "enabled": true],
            ],
        ])
        expect(!wholeTree.complete && wholeTree.primaryTextElement == nil,
               "matching Cua counts do not prove a complete projection")
        let overclaimed = CuaSnapshot.parse([
            "element_count": 9, "total_element_count": 9,
            "elements": [["element_index": 0, "role": "AXTextArea", "element_token": "s:0"]],
        ])
        expect(!overclaimed.complete, "a reported count never outvotes the elements actually parsed")
        // A malformed reply, or a same-user process squatting the socket, must be refused, never crash the
        // app (review finding: a uniquing dictionary built from duplicate indices traps).
        let duplicated = CuaSnapshot.parse([
            "element_count": 3, "total_element_count": 3,
            "elements": [
                ["element_index": 0, "role": "AXWindow", "element_token": "s:0"],
                ["element_index": 1, "role": "AXWebArea", "parent_index": 0, "element_token": "s:1"],
                ["element_index": 1, "role": "AXTextArea", "parent_index": 1, "element_token": "s:1b"],
            ],
        ])
        expect(duplicated.elements.count == 3, "duplicate element indices parse without trapping")
        _ = duplicated.primaryTextElement
        expect(true, "selection over a duplicated tree completes safely")
        let flagOnly = CuaSnapshot.parse([
            "elements_complete": true,
            "elements": [["element_index": 0, "role": "AXTextArea", "element_token": "s:0"]],
        ])
        expect(flagOnly.complete, "a driver that does set the flag is still believed")
        let malformedFlag = CuaSnapshot.parse([
            "elements_complete": true,
            "elements": [
                ["element_index": 0, "role": "AXWindow", "element_token": "s:0"],
                ["element_index": 1, "element_token": "s:1"],
            ],
        ])
        expect(!malformedFlag.complete, "a complete flag cannot hide a malformed tree element")
        expect(!duplicated.complete, "duplicate indices make the entire Cua tree incomplete")

        func element(_ index: Int, _ role: String, label: String? = nil, value: String? = nil,
                     parent: Int? = nil) -> CuaElement {
            CuaElement(index: index, token: "s:\(index)", role: role, label: label, value: value,
                       parentIndex: parent, enabled: true)
        }
        func tree(_ elements: [CuaElement]) -> CuaSnapshot {
            CuaSnapshot(id: "s", degraded: false, degradedReason: nil, refused: false, complete: true,
                        elements: elements)
        }
        expect(tree([element(0, "AXTextArea", value: "body"), element(1, "AXSearchField")])
                .primaryTextElement?.index == 0,
               "the document body outranks a toolbar search field")
        expect(tree([element(0, "AXTextArea"), element(1, "AXTextArea")]).primaryTextElement == nil,
               "two equal text bodies are ambiguous — refuse, never guess")
        // Web content echo-confirms AX writes the DOM never sees; the driver distrusts readback there, as must
        // Velora.
        expect(tree([element(0, "AXGroup"), element(1, "AXWebArea", parent: 0),
                     element(2, "AXTextArea", value: "", parent: 1)]).primaryTextElement == nil,
               "a text element under an AXWebArea is never a background target")
        // The driver folds a text area's value into its label; text the plan typed must never come back as an
        // app-authored label.
        expect(element(0, "AXTextArea", label: "typed by the plan", value: "typed by the plan").authoredLabel
               == nil,
               "a label identical to the value is not an authored label")
        expect(element(0, "AXTextField", label: "Message Himesh", value: "draft").authoredLabel
               == "Message Himesh",
               "a label distinct from the value is app-authored")
    }

    private static func testBackgroundActionGate() {
        func route(_ bundleID: String, target: String = "Notes", front: String? = "Ghostty",
                   frontBundle: String? = "com.mitchellh.ghostty", enabled: Bool = true) -> Bool {
            BackgroundActionGate.shouldRoute(
                enabled: enabled, targetName: target, targetBundleID: bundleID,
                frontmostName: front, frontmostBundleID: frontBundle)
        }
        expect(route("com.apple.notes"), "a native app that is not frontmost routes to the background")
        expect(!route("com.apple.notes", enabled: false), "the setting turns routing off")
        expect(route("com.tinyspeck.slackmacgap", target: "Slack"),
               "a non-sending draft does not need an app-specific route rule")
        expect(!route("com.google.chrome"), "browsers refuse this native background path")
        expect(!route("com.apple.notes", target: "Notes", front: "Notes", frontBundle: "com.apple.notes"),
               "acting on the app the user is in stays foreground")
        // Bundle identity is the guard: AppKit and the driver disagree on display names often enough that
        // name matching alone fails open.
        expect(!route("com.microsoft.vscode", target: "Visual Studio Code", front: "Code",
                      frontBundle: "com.microsoft.VSCode"),
               "the same app under two display names is caught by bundle id")
        // An unreadable frontmost app is no permission to drive something "in the background" of it.
        expect(!route("com.apple.notes", front: nil, frontBundle: nil),
               "an unreadable frontmost app blocks routing")

        let system = FakeActionHost()
        system.frontmost = ("Ghostty", "com.mitchellh.ghostty")
        system.appsByName["Slack"] = ("Slack", "com.tinyspeck.slackmacgap")
        let starter = FakeDaemonStarter()
        let host = makeRoutedHost(system: system, transport: FakeCuaTransport(), starter: starter,
                                  localApps: ["Slack": "com.tinyspeck.slackmacgap"])
        host.beginActionInputSession(
            command: "Can you open Slack and draft a message to Hemesh saying that the new build is live")
        expect(host.openApp(named: "Slack") == "Slack"
               && system.frontmost?.bundleID == "com.tinyspeck.slackmacgap" && !host.isDrivingInBackground
               && starter.starts == 0,
               "an explicit open-and-draft brings Slack forward before recipient navigation")
        host.endActionInputSession()
        expect(system.frontmost?.bundleID == "com.tinyspeck.slackmacgap",
               "ending a refused draft does not hide the explicitly opened app")
    }

    /// Web commands leave the background route: a browser page cannot be driven in the background, so a URL,
    /// or a browser the user is not in, opens in the foreground (owner decision, 2026-09-28). Refusing both
    /// failed every web command after identical retries ("open YouTube and play Bollywood lo-fi").
    private static func testBackgroundWebHandoff() {
        let url = URL(string: "https://www.youtube.com/results?search_query=bollywood+lofi")!
        let browsers = ["Google Chrome": "com.google.Chrome", "Notes": "com.apple.Notes"]

        let system = FakeActionHost()
        system.frontmost = ("Orca", "com.stablyai.orca")
        system.appsByName["Google Chrome"] = ("Google Chrome", "com.google.Chrome")
        let starter = FakeDaemonStarter()
        let host = makeRoutedHost(
            system: system, transport: FakeCuaTransport(), starter: starter, localApps: browsers)
        expect(host.openURL(url), "background mode opens a URL in the foreground")
        expect(system.openedURLs == [url], "the URL goes to the foreground host unchanged")
        expect(host.openApp(named: "Google Chrome") == "Google Chrome"
               && system.log.contains("openApp(Google Chrome)"),
               "a browser the user is not in comes forward")
        expect(starter.starts == 0, "web handoff never starts the background driver")

        let routedSystem = FakeActionHost()
        routedSystem.frontmost = ("Ghostty", "com.mitchellh.ghostty")
        let transport = FakeCuaTransport()
        scriptNotesWorld(transport)
        let routed = makeRoutedHost(system: routedSystem, transport: transport, localApps: browsers)
        _ = routed.openApp(named: "Notes")
        expect(routed.isDrivingInBackground, "fixture: Notes is driven in the background")
        expect(routed.openURL(url) && routedSystem.openedURLs == [url],
               "a URL opens in the foreground mid-action")
        expect(!routed.isDrivingInBackground, "a URL leaves the background route")
    }

    /// A browser is recognised however many copies run, and before it runs. Field failure (2026-09-28): the
    /// user's Chrome plus an automation profile made the name "ambiguous", so "open_app Google Chrome" failed.
    private static func testBrowserResolution() {
        let chrome = (name: "Google Chrome", bundleID: "com.google.Chrome")
        let orca = (name: "Orca", bundleID: "com.stablyai.orca")
        expect(BackgroundRoutingActionHost.uniqueApp(for: "Google Chrome", in: [chrome, orca, chrome])?.bundleID
               == "com.google.Chrome", "two processes of one bundle resolve to that app")
        expect(BackgroundRoutingActionHost.uniqueApp(
                for: "Notes", in: [("Notes", "com.apple.Notes"), ("Notes", "com.example.notes")]) == nil,
               "two different apps with one name stay ambiguous")
        expect(BackgroundRoutingActionHost.uniqueApp(for: "Google Chrome", in: [orca]) == nil,
               "an app that is not running does not resolve")

        let launches: [(String, [(name: String, bundleID: String)], [String: String])] = [
            ("Chrome running twice", [orca, chrome, chrome], [:]),
            ("Chrome installed but not running",
             [orca], ["Google Chrome": "com.google.Chrome", "Notes": "com.apple.Notes"]),
        ]
        for (label, running, installed) in launches {
            let system = FakeActionHost()
            system.frontmost = orca
            system.appsByName["Google Chrome"] = chrome
            let starter = FakeDaemonStarter()
            let host = makeRoutedHost(system: system, transport: FakeCuaTransport(), starter: starter,
                                      runningApps: running, installedApps: installed)
            expect(host.openApp(named: "Google Chrome") == "Google Chrome"
                   && system.log.contains("openApp(Google Chrome)"), "\(label): Chrome comes forward")
            expect(starter.starts == 0, "\(label): never starts the background driver")
        }

        // Several copies: the one the user touched last. The newest launch is usually the automation copy
        // (review, 0.28), and an automation tool's copy (live, 2026-09-28: Chrome with
        // --remote-debugging-port, Puppeteer with --enable-automation) is never the user's.
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let newer = Date(timeIntervalSince1970: 3_000)
        let picks: [(String, [(pid: Int, activated: Date?, automated: Bool)], [Int], Int?)] = [
            ("the copy activated last wins, even behind another's window",
             [(7066, old, false), (16137, new, false)], [700, 7066, 16137], 16137),
            ("activation wins when its windows are on another Space",
             [(7066, new, false), (16137, nil, false)], [700, 16137], 7066),
            ("with no activation seen, the front-most window decides",
             [(7066, nil, false), (16137, nil, false)], [700, 16137, 7066], 16137),
            ("with no signal, no pick: LaunchServices decides",
             [(7066, nil, false), (16137, nil, false)], [700], nil),
            ("no copies, no pick", [], [700], nil),
            ("the only user copy wins over an automation copy",
             [(7066, nil, false), (16137, newer, true)], [16137, 7066], 7066),
            ("among user copies, the one activated last",
             [(7066, old, false), (8000, new, false), (16137, newer, true)], [16137], 8000),
            // With the user's Chrome quit, a link must not land in an agent's copy (review, 0.28).
            ("an automation copy is never picked", [(10541, nil, true), (16137, new, true)], [16137], nil),
        ]
        for (label, copies, owners, expected) in picks {
            expectEqual(AppCopies.latestUsed(copies, windowOwners: owners), expected, label)
        }
        expect(AppCopies.onlyAutomation([true, true]) && AppCopies.onlyAutomation([true]),
               "only automation copies running: start the user's own")
        expect(!AppCopies.onlyAutomation([true, false]) && !AppCopies.onlyAutomation([]),
               "a user copy running, or none: no new copy")
        let binary = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        for arguments in [
            ["--remote-debugging-port=54357", "--user-data-dir=/p"], ["--enable-automation", "--headless=new"],
            ["--remote-debugging-pipe"], ["--headless"],
        ] {
            expect(AppCopies.isAutomationLaunch([binary] + arguments), "\(arguments) marks an automation copy")
        }
        let userLaunch = [binary, "--profile-directory=Default", "--remote-debugging-portal"]
        expect(!AppCopies.isAutomationLaunch(userLaunch),
               "a user's launch is not automation")
    }

    /// "Play X on YouTube" is a fixed skill (owner decision, 2026-09-28). It replaces a field failure: once
    /// Chrome came forward the planner typed into the page 4×, which the foreground host cannot do, and the
    /// first video sat ~940 AX nodes deep, past the 500-node snapshot.
    private static func testYouTubeSkill() {
        let search = YouTubeSkill.resultsURL(query: "Bollywood Lo-Fi & chill")!
        expect(search.host == "www.youtube.com" && search.path == "/results"
               && URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                   == "Bollywood Lo-Fi & chill", "a search keeps the whole query, got \(search)")
        // The page Chrome shows may re-encode the query.
        let lofi = URL(string: "https://www.youtube.com/results?search_query=Bollywood+Lo-Fi+music")!
        let reencoded = URL(string: "https://www.youtube.com/results?search_query=bollywood%20lo-fi%20music")!
        let jazz = URL(string: "https://www.youtube.com/results?search_query=jazz")!
        expect(YouTubeSkill.sameSearch(reencoded, lofi), "a re-encoded results page is the same search")
        expect(!YouTubeSkill.sameSearch(jazz, lofi), "another search is not the one the plan opened")
        expectTable("only a /watch page is a video", [
            ("https://www.youtube.com/watch?v=KRA26LhuTP4&list=RDKRA26LhuTP4", true),
            ("https://www.youtube.com/shorts/abc", false),
            ("https://evil.example/watch?v=KRA26LhuTP4", false),
        ]) { YouTubeSkill.isWatchURL(URL(string: $0)!) }

        // Background mode: the press runs in the foreground browser.
        let played = ActionVideoReceipt(
            appName: "Google Chrome", bundleID: "com.google.Chrome",
            watchURL: URL(string: "https://www.youtube.com/watch?v=KRA26LhuTP4")!)
        let system = FakeActionHost()
        system.frontmost = ("Google Chrome", "com.google.Chrome")
        system.videoReceipt = played
        let routed = makeRoutedHost(system: system, transport: FakeCuaTransport())
        expect(routed.playFirstVideo(from: lofi, isCancelled: { false }) == played
               && system.playedFrom == [lofi], "the routing host hands the press to the foreground host")
        _ = routed.playFirstVideo(from: lofi, isCancelled: { true })
        expect(system.sawCancelDuringPlay == true, "the routing host passes the cancel check through")
    }

    /// Counts daemon starts, so a test can prove a non-routable action never
    /// brings the automation surface up.
    final class FakeDaemonStarter {
        private(set) var starts = 0
        var healthy = true
        func ensure() -> Bool {
            starts += 1
            return healthy
        }
    }

    static func makeRoutedHost(
        system: FakeActionHost, transport: FakeCuaTransport,
        enabled: Bool = true, healthy: Bool = true, accessibilityGranted: Bool = true,
        starter: FakeDaemonStarter? = nil, endDaemon: @escaping () -> Void = {},
        nativeMedia: NativeMediaAutomation = .shared,
        processIdentity: @escaping (Int) -> CuaProcessIdentity? = {
            CuaProcessIdentity(pid: pid_t($0), startSeconds: 1, startMicroseconds: 1)
        },
        launchHidden: ((String) -> (pid: Int, bundleID: String)?)? = nil,
        visualRecords: @escaping ([String: Any]) -> [CuaVisualTextRecord]? = { _ in nil },
        nativeSnapshot: @escaping (Int, Int, String, CGRect) -> ScreenActionUISnapshot? = { _, _, _, _ in nil },
        nativePress: @escaping (Int, ScreenAXReadback?, ScreenActionUISnapshot) -> Bool = { _, _, _ in false },
        nativeWrite: @escaping (String, String, Int, ScreenActionUISnapshot) -> Bool = { _, _, _, _ in false },
        nativeFind: @escaping (ScreenActionUISnapshot, String) -> ScreenActionUISnapshot? = { _, _ in nil },
        nativeSet: @escaping (Int, ActionUISetState, ScreenActionUISnapshot) -> ActionUISetResult = { _, _, _ in
            .stale
        },
        nativeMenuPress: @escaping ([String], ScreenActionUISnapshot)
            -> ScreenContext.MenuPressResult = { _, _ in .refused },
        menuBar: @escaping (Int, String) -> ActionMenuBar? = { _, _ in nil },
        invalidateMenuBar: @escaping (Int) -> Void = { _ in },
        restoreForeground: @escaping (ActionWindowIdentity, () -> Bool) -> Bool = { _, _ in false },
        userFocusForWindow: @escaping (Int) -> ActionWindowIdentity? = { _ in nil },
        localApps: [String: String] = ["Notes": "com.apple.Notes", "Slack": "com.tinyspeck.slackmacgap"],
        runningApps: [(name: String, bundleID: String)]? = nil,
        installedApps: [String: String] = [:]
    ) -> BackgroundRoutingActionHost {
        if system.foregroundWindowValue == nil, let front = system.frontmost {
            system.foregroundWindowValue = ActionWindowIdentity(
                name: front.name, bundleID: front.bundleID, pid: 700, windowID: 70)
        }
        return BackgroundRoutingActionHost(
            system: system, transport: transport,
            backgroundEnabled: { enabled }, accessibilityGranted: { accessibilityGranted },
            ensureDaemon: { _ in starter?.ensure() ?? healthy }, endDaemon: endDaemon,
            bundleForPID: { fakeBundleID($0, transport: transport) },
            launchInactive: launchHidden ?? { _ in nil },
            nativeMedia: nativeMedia, processIdentity: processIdentity, visualRecords: visualRecords,
            nativeSnapshot: nativeSnapshot, nativePress: nativePress, nativeWrite: nativeWrite,
            nativeFind: nativeFind, nativeSet: nativeSet,
            nativeMenuPress: nativeMenuPress, menuBar: menuBar,
            invalidateMenuBar: invalidateMenuBar, restoreForeground: restoreForeground,
            userFocusForWindow: userFocusForWindow,
            localResolve: { name in
                // A running-process list goes through the production rule.
                if let runningApps { return BackgroundRoutingActionHost.uniqueApp(for: name, in: runningApps) }
                let names = Array(localApps.keys)
                guard let index = AppMatcher.bestMatch(for: name, in: names) else { return nil }
                return (names[index], localApps[names[index]] ?? "")
            },
            installedResolve: { name in
                // Same matcher as InstalledApps.url(forName:).
                let names = Array(installedApps.keys)
                guard let index = AppMatcher.bestMatch(for: name, in: names) else { return nil }
                return (names[index], installedApps[names[index]] ?? "")
            })
    }

    private static func fakeBundleID(_ pid: Int, transport: FakeCuaTransport) -> String? {
        guard let apps = transport.responses["list_apps"]?["apps"] as? [[String: Any]] else { return nil }
        return apps.first { ($0["pid"] as? Int) == pid }?["bundle_id"] as? String
    }

    /// Scripts the driver's view: `apps` (name, bundle id, pid) all running, and `windows`.
    private static func cuaScriptWorld(
        _ transport: FakeCuaTransport, apps: [(String, String, Int)], windows: [[String: Any]]
    ) {
        transport.responses["list_apps"] = ["apps": apps.map {
            ["name": $0.0, "bundle_id": $0.1, "pid": $0.2, "running": true] as [String: Any]
        }]
        transport.responses["list_windows"] = ["windows": windows]
    }

    /// One layer-0 window as `list_windows` reports it; a nil `z` leaves `z_index` out.
    private static func cuaWindow(
        pid: Int, id: Int, title: String, z: Int? = 1, width: Double = 800, height: Double = 600,
        origin: CGPoint? = nil, onCurrentSpace: Bool = true
    ) -> [String: Any] {
        var bounds: [String: Any] = ["width": width, "height": height]
        if let origin {
            bounds["x"] = Double(origin.x)
            bounds["y"] = Double(origin.y)
        }
        var window: [String: Any] = [
            "pid": pid, "window_id": id, "layer": 0, "bounds": bounds, "title": title,
            "on_current_space": onCurrentSpace,
        ]
        if let z { window["z_index"] = z }
        return window
    }

    private static func testWindowlessRouting() {
        let system = FakeActionHost()
        system.frontmost = ("Ghostty", "com.mitchellh.ghostty")
        let transport = FakeCuaTransport()
        // Finder owns small utility surfaces with no ordinary window fit for automation; they do not turn
        // process readiness into a guessed window capability.
        cuaScriptWorld(transport, apps: [("Finder", "com.apple.finder", 502)],
                       windows: [cuaWindow(pid: 502, id: 12, title: "", width: 120, height: 40)])
        let host = makeRoutedHost(
            system: system, transport: transport, localApps: ["Finder": "com.apple.finder"])
        host.beginActionInputSession(command: "tidy Finder")
        expect(host.openApp(named: "Finder") == nil, "a process without a window is not an open app")
        expect(system.frontmost?.name == "Ghostty" && !system.log.contains("openApp(Finder)"),
               "failed app presentation never brings the app forward")

        func textEditWorld(pid: Int) -> (FakeActionHost, FakeCuaTransport) {
            let system = FakeActionHost()
            system.frontmost = ("Ghostty", "com.mitchellh.ghostty")
            let transport = FakeCuaTransport()
            cuaScriptWorld(transport, apps: [("TextEdit", "com.apple.TextEdit", pid)], windows: [])
            return (system, transport)
        }
        func restore(_ system: FakeActionHost) -> (ActionWindowIdentity, () -> Bool) -> Bool {
            { target, allowed in
                guard allowed() else { return false }
                system.frontmost = (target.name, target.bundleID)
                system.foregroundWindowValue = target
                return true
            }
        }
        let (textSystem, textTransport) = textEditWorld(pid: 503)
        var materializations = 0
        let telegramWindow = ActionWindowIdentity(
            name: "Telegram", bundleID: "ru.keepcoder.Telegram", pid: 800, windowID: 80)
        let textHost = makeRoutedHost(
            system: textSystem, transport: textTransport,
            launchHidden: { bundleID in
                materializations += 1
                textTransport.responses["list_windows"] = ["windows": [
                    cuaWindow(pid: 503, id: 13, title: "Untitled", z: nil, onCurrentSpace: false),
                ]]
                return (503, bundleID)
            },
            restoreForeground: restore(textSystem),
            userFocusForWindow: { $0 == telegramWindow.windowID ? telegramWindow : nil },
            localApps: ["TextEdit": "com.apple.TextEdit"])
        textHost.beginActionInputSession(command: "type hello in TextEdit")
        expect(textHost.openApp(named: "TextEdit") == "TextEdit" && materializations == 1,
               "a native inactive launch materializes a windowless app")
        expect(textSystem.frontmost?.name == "Ghostty",
               "window materialization preserves the user's foreground app")
        UserInputActivity.noteWindow(telegramWindow.windowID, at: UserInputActivity.mark())
        textSystem.frontmost = ("TextEdit", "com.apple.TextEdit")
        textSystem.foregroundWindowValue = ActionWindowIdentity(
            name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 503, windowID: 13)
        expect(textHost.prepareInteraction() == .ready && textSystem.foregroundWindowValue == telegramWindow,
               "a late self-activation restores the user's latest window")

        let (failedSystem, failedTransport) = textEditWorld(pid: 504)
        var failedLaunches = 0
        let failedHost = makeRoutedHost(
            system: failedSystem, transport: failedTransport,
            launchHidden: { bundleID in
                failedLaunches += 1
                failedSystem.frontmost = ("TextEdit", bundleID)
                failedSystem.foregroundWindowValue = ActionWindowIdentity(
                    name: "TextEdit", bundleID: bundleID, pid: 504, windowID: 14)
                return (504, bundleID)
            },
            restoreForeground: restore(failedSystem), localApps: ["TextEdit": "com.apple.TextEdit"])
        failedHost.beginActionInputSession(command: "type hello in TextEdit")
        expect(failedHost.openApp(named: "TextEdit") == nil && failedLaunches == 1
               && failedHost.actionFailureReason != nil,
               "a missing materialized window is a terminal route failure")
        expect(failedSystem.frontmost?.name == "Ghostty" && failedTransport.callCount("launch_app") == 0
               && failedTransport.callCount("bring_to_front") == 0,
               "failed materialization restores focus without Cua mutation")
    }

    /// The user in Ghostty and Music (pid 503) routed in the background with native media automation.
    /// Returns nil, after a failed check, if Music cannot be routed.
    private static func routedMusicFixture(
        _ fixture: String, windowState: [String: Any] = [
            "degraded": true, "degraded_reason": "ax_window_unresolved", "elements_complete": false,
            "element_count": 0, "total_element_count": 0, "elements": [],
        ],
        generation: (() -> CuaProcessIdentity)? = nil, read: @escaping () -> MediaPlaybackCoordinator.Snapshot
    ) -> (system: FakeActionHost, transport: FakeCuaTransport, host: BackgroundRoutingActionHost,
          provider: FakeNativeMediaProvider)? {
        let system = FakeActionHost()
        system.frontmost = ("Ghostty", "com.mitchellh.ghostty")
        let transport = FakeCuaTransport()
        cuaScriptWorld(transport, apps: [("Music", "com.apple.Music", 503)],
                       windows: [cuaWindow(pid: 503, id: 13, title: "Music")])
        transport.responses["get_window_state"] = windowState
        let provider = FakeNativeMediaProvider(pid: 503)
        let launched = CuaProcessIdentity(pid: 503, startSeconds: 1, startMicroseconds: 1)
        let media = NativeMediaAutomation(
            providers: [provider], bundleForPID: { $0 == 503 ? "com.apple.Music" : nil },
            processIdentity: { $0 == 503 ? (generation?() ?? launched) : nil }, read: read, sleep: { _ in })
        let host = makeRoutedHost(system: system, transport: transport, nativeMedia: media,
                                  processIdentity: { $0 == 503 ? (generation?() ?? launched) : nil },
                                  localApps: ["Music": "com.apple.Music"])
        host.beginActionInputSession(command: "play music")
        _ = host.openApp(named: "Music")
        guard host.frontmostApp()?.bundleID == "com.apple.Music" else {
            expect(false, "\(fixture): Music is routed in the background")
            return nil
        }
        return (system, transport, host, provider)
    }

    private static func testRoutedMediaControl() {
        let targetID = AudioObjectID(71)
        func audio(_ playing: Bool) -> MediaPlaybackCoordinator.Snapshot {
            MediaPlaybackCoordinator.Snapshot(
                processes: [targetID], playing: playing ? [targetID] : [],
                bundleIDs: [targetID: "com.apple.Music"], pids: [targetID: 503])
        }
        func cuaMutations(_ transport: FakeCuaTransport) -> Int {
            ["click", "type_text", "press_key"].reduce(0) { $0 + transport.callCount($1) }
        }

        var reads = 0
        if let music = routedMusicFixture("playback", read: { defer { reads += 1 }; return audio(reads > 0) }) {
            let played = ActionExecutor(host: music.host, command: "play music", approve: { _ in false },
                                        isCancelled: { false }).run(.system(action: "media_play", value: nil))
            expect(played == .done() && music.provider.commands == [.play]
                   && cuaMutations(music.transport) == 0 && music.system.frontmost?.name == "Ghostty",
                   "one exact native command verifies playback without focus theft")
        }

        if let music = routedMusicFixture("input lease", read: {
            UserInputActivity.noteWindow(13, at: UserInputActivity.mark())
            return audio(false)
        }) {
            expect(music.host.mediaControl(.play) != .verified && music.provider.commands.isEmpty
                   && cuaMutations(music.transport) == 0,
                   "target-window input invalidates native media before send")
        }

        var mediaIdentity = CuaProcessIdentity(pid: 503, startSeconds: 1, startMicroseconds: 1)
        if let music = routedMusicFixture("PID reuse", generation: { mediaIdentity }, read: { audio(false) }) {
            mediaIdentity = CuaProcessIdentity(pid: 503, startSeconds: 2, startMicroseconds: 1)
            expect(music.host.mediaControl(.play) == .unavailable && music.provider.commands.isEmpty
                   && cuaMutations(music.transport) == 0,
                   "a recycled target PID cannot consume native media authority")
        }

        if let music = routedMusicFixture("readback", read: { audio(false) }) {
            expect(music.host.mediaControl(.play) == .unavailable && music.provider.commands == [.play]
                   && cuaMutations(music.transport) == 0, "native media without matching readback fails closed")
        }

        if let music = routedMusicFixture("occupancy", read: { audio(false) }) {
            music.system.frontmost = ("Music", "com.apple.Music")
            expect(music.host.mediaControl(.play) == .unavailable && music.provider.commands.isEmpty
                   && cuaMutations(music.transport) == 0,
                   "entering the target cancels native media before send")
        }
    }

    private static func testPoisonedNativeReady() {
        let healthy: [String: Any] = [
            "snapshot_id": "music", "degraded": false, "elements_complete": true,
            "element_count": 0, "total_element_count": 0, "elements": [],
        ]
        guard let music = routedMusicFixture("replay", windowState: healthy, read: {
            MediaPlaybackCoordinator.Snapshot(processes: [], playing: [], bundleIDs: [:], pids: [:])
        }) else { return }
        // Drop readiness without poisoning it, then replay the same healthy snapshot ID once native media is
        // available again: the replay must not win back the authority.
        music.provider.permissionStatus = OSStatus(errAEEventWouldRequireUserConsent)
        music.transport.failing.insert("get_window_state")
        expect(music.host.frontmostApp() == nil, "a transient exact-read outage drops readiness")
        music.transport.failing.remove("get_window_state")
        music.provider.permissionStatus = noErr
        expect(music.host.frontmostApp() == nil
               && music.host.mediaControl(.play) == .unavailable && music.provider.commands.isEmpty,
               "a healthy repeated snapshot cannot resurrect poisoned authority")
    }

    /// An explicitly exhaustive native-window fixture.
    private static func noteWindowState(
        snapshot: String = "s00000001", value: String = "",
        elementsComplete: Bool = true, buttonToken: String? = nil
    ) -> [String: Any] {
        [
            "snapshot_id": snapshot, "degraded": false, "elements_complete": elementsComplete,
            "element_count": 3, "total_element_count": 3,
            "elements": [
                ["element_index": 0, "role": "AXWindow", "label": "My Note", "element_token": "\(snapshot):0"],
                ["element_index": 1, "role": "AXTextArea", "value": value, "parent_index": 0,
                 "element_token": "\(snapshot):1", "enabled": true],
                ["element_index": 2, "role": "AXButton", "label": "Open Sidebar", "parent_index": 0,
                 "element_token": buttonToken ?? "\(snapshot):2", "enabled": true],
            ],
        ]
    }

    static func scriptNotesWorld(_ transport: FakeCuaTransport) {
        transport.freshWindowSnapshots = true
        cuaScriptWorld(transport,
                       apps: [("Notes", "com.apple.Notes", 500), ("Slack", "com.tinyspeck.slackmacgap", 501)],
                       windows: [cuaWindow(pid: 500, id: 9, title: "My Note", z: 10, origin: .zero)])
        transport.responses["get_window_state"] = noteWindowState()
    }

    private static func testNativeBackgroundRouting() {
        let notesID = "com.apple.Notes"
        let ghostty = ActionWindowIdentity(
            name: "Ghostty", bundleID: "com.mitchellh.ghostty", pid: 700, windowID: 70)
        let notesWindow = ActionWindowIdentity(name: "Notes", bundleID: notesID, pid: 500, windowID: 9)
        let telegram = ActionWindowIdentity(
            name: "Telegram", bundleID: "ru.keepcoder.Telegram", pid: 800, windowID: 80)
        let unresolved: [String: Any] = [
            "degraded": true, "degraded_reason": "ax_window_unresolved", "elements": [],
        ]
        func show(_ system: FakeActionHost, _ window: ActionWindowIdentity) {
            system.frontmost = (window.name, window.bundleID)
            system.foregroundWindowValue = window
        }
        /// The user in Ghostty's window 70, and the driver seeing one Notes window.
        func notesWorld() -> (FakeActionHost, FakeCuaTransport) {
            let system = FakeActionHost()
            show(system, ghostty)
            let transport = FakeCuaTransport()
            scriptNotesWorld(transport)
            return (system, transport)
        }
        /// The host's native tree; a missing tree fails the check `missing` names.
        func reobserve(_ host: BackgroundRoutingActionHost, _ missing: String) -> ActionUISnapshot? {
            let snapshot = host.uiSnapshot()
            if snapshot == nil { expect(false, missing) }
            return snapshot
        }
        /// Begins `command`, routes Notes in the background and observes its native tree.
        func observe(
            _ host: BackgroundRoutingActionHost, _ command: String, _ missing: String
        ) -> ActionUISnapshot? {
            host.beginActionInputSession(command: command)
            _ = host.openApp(named: "Notes")
            _ = host.frontmostApp()
            return reobserve(host, missing)
        }
        /// The control the snapshot lists at `index`.
        func at(_ index: Int, _ snapshot: ActionUISnapshot) -> ActionUIElement {
            snapshot.elements.first { $0.index == index }!
        }

        /// A native field a write may replace only from the value it last saw.
        final class NotesField {
            var value: String
            init(_ value: String) { self.value = value }
            func write(_ next: String, over prior: String) -> Bool {
                guard value == prior else { return false }
                value = next
                return true
            }
        }

        let dummy = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let siblingDummy = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier + 1)
        let searchDummy = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier + 2)
        var favoritesSelected = false
        var aboutShown = false
        func makeNative(_ writeBaseline: String = "", bodyLabel: String? = "Body") -> ScreenActionUISnapshot {
            func child(_ index: Int, _ role: String, _ label: String?, _ actions: [String] = [],
                       selected: Bool = false, focused: Bool = false) -> ActionUIElement {
                ActionUIElement(index: index, parentIndex: 0, depth: 1, role: role, label: label, frame: nil,
                                actions: actions, selected: selected, focused: focused)
            }
            var elements = [
                ActionUIElement(index: 0, parentIndex: nil, depth: 0, role: "AXWindow", label: "My Note",
                                frame: CGRect(x: 0, y: 0, width: 800, height: 600), actions: []),
                child(1, "AXTextArea", bodyLabel, [ActionUICapability.axFocus], focused: true),
                child(2, "AXRow", "Favorites", [ActionUICapability.axPress], selected: favoritesSelected),
                child(3, "AXTextArea", "Other", [ActionUICapability.axFocus]),
                child(4, "AXSearchField", "Search", [ActionUICapability.axFocus]),
                child(5, "AXButton", "About", [ActionUICapability.axPress]),
            ]
            if aboutShown { elements.append(child(6, "AXStaticText", "About This Mac")) }
            let observation = ActionUISnapshot(
                id: aboutShown ? "native-3" : favoritesSelected ? "native-2" : "native-1", source: .native,
                appName: "Notes", bundleID: notesID, windowTitle: "My Note", windowID: 9,
                complete: true, elements: elements)
            return ScreenActionUISnapshot(
                observation: observation, applicationElement: dummy, focusedWindow: dummy,
                elementsByIndex: [
                    0: dummy, 1: dummy, 2: dummy, 3: siblingDummy, 4: searchDummy, 5: dummy, 6: siblingDummy,
                ],
                pressReadbacks: [2: .selected(true)],
                writeBaselines: [1: writeBaseline, 3: writeBaseline, 4: writeBaseline])
        }

        let (system, transport) = notesWorld()
        let body = NotesField("")
        var writes: [(value: String, prior: String, index: Int)] = []
        var presses: [(index: Int, expected: ScreenAXReadback?)] = []
        var restoredWindows: [ActionWindowIdentity] = []
        let host = makeRoutedHost(
            system: system, transport: transport,
            endDaemon: { transport.responses["list_windows"] = ["windows": []] },
            nativeSnapshot: { pid, windowID, title, bounds in
                guard pid == 500, windowID == 9, title == "My Note",
                      bounds == CGRect(x: 0, y: 0, width: 800, height: 600) else { return nil }
                return makeNative()
            },
            nativePress: { index, expected, _ in
                presses.append((index, expected))
                if index == 2 { favoritesSelected = true } else if index == 5 { aboutShown = true }
                show(system, notesWindow)
                return true
            },
            nativeWrite: { next, prior, index, _ in
                guard body.write(next, over: prior) else { return false }
                writes.append((next, prior, index))
                show(system, telegram)
                UserInputActivity.noteWindow(80, at: UserInputActivity.mark())
                return true
            },
            restoreForeground: { target, allowed in
                guard allowed() else { return false }
                restoredWindows.append(target)
                show(system, target)
                return allowed()
            })
        guard let before = observe(host, "write hello in My Note",
                                   "the exact native background tree is available") else { return }
        expect(before.source == .native && before.id == "native-1",
               "public AX is preferred over a Cua mutation tree")
        expect(before.elements.first(where: { $0.index == 1 })?.actions.isEmpty == true,
               "background observations do not advertise AXFocus")
        expect(host.writeText("hello", into: at(1, before), snapshotID: before.id, replace: false)
               && writes.count == 1 && writes[0].prior.isEmpty
               && writes[0].value == "hello" && writes[0].index == 1,
               "native background text compare-and-sets the exact field")
        expect(system.frontmost?.name == "Telegram" && system.foregroundWindowValue?.windowID == 80,
               "a concurrent Telegram switch remains untouched")

        guard let after = reobserve(host, "the native tree can be re-observed after writing") else { return }
        expect(host.pressElement(at(2, after), snapshotID: after.id) == .pressed
               && presses.count == 1 && presses[0].index == 2 && presses[0].expected == .selected(true)
               && restoredWindows.map(\.windowID) == [80] && system.foregroundWindowValue?.windowID == 80,
               "a self-activating native press restores the exact user window")
        show(system, notesWindow)
        guard let selected = reobserve(host, "the pressed native row can be re-observed") else { return }
        expect(restoredWindows.map(\.windowID) == [80, 80] && system.foregroundWindowValue?.windowID == 80,
               "a delayed target activation is repaired before observation")
        expect(at(2, selected).selected, "the fresh native tree shows the row selected")
        guard let aboutBefore = reobserve(host, "the native navigation button is available") else { return }
        expect(host.pressElement(at(5, aboutBefore), snapshotID: aboutBefore.id) == .pressed
               && presses.count == 2 && presses[1].index == 5 && presses[1].expected == nil,
               "an exact AXPress without a readback runs once")
        expect(host.pressElement(at(5, aboutBefore), snapshotID: aboutBefore.id) == .stale && presses.count == 2,
               "a press spends the look it was made from")
        guard let aboutAfter = reobserve(host, "the navigation effect has a fresh native tree") else { return }
        expect(aboutAfter.elements.contains { $0.label == "About This Mac" }, "the next look shows what it did")
        expect(!host.typeText("legacy", expecting: notesID)
               && !host.pressKey(name: "return", mods: [], expecting: notesID),
               "keystrokes never go to a window behind the user's")
        let mutations: Set = ["click", "type_text", "press_key", "bring_to_front", "launch_app"]
        expect(transport.calls.allSatisfy { !mutations.contains($0.tool) },
               "automatic background execution uses Cua read-only")
        system.onEndInputSession = { show(system, notesWindow) }
        host.endActionInputSession()
        expect(restoredWindows.map(\.windowID) == [80, 80, 80, 80]
               && system.foregroundWindowValue?.windowID == 80,
               "teardown drains a target activation before dropping the lease")

        favoritesSelected = false
        aboutShown = false
        let (raceSystem, raceTransport) = notesWorld()
        let raceBody = NotesField("")
        var raceRestores: [Int] = []
        let raceHost = makeRoutedHost(
            system: raceSystem, transport: raceTransport,
            nativeSnapshot: { _, _, _, _ in makeNative(raceBody.value) },
            nativeWrite: { next, prior, _, _ in
                guard raceBody.write(next, over: prior) else { return false }
                show(raceSystem, notesWindow)
                return true
            },
            restoreForeground: { target, allowed in
                raceRestores.append(target.windowID)
                if raceRestores.count == 1 {
                    show(raceSystem, target)
                    UserInputActivity.noteWindow(80, at: UserInputActivity.mark())
                    return allowed()
                }
                guard allowed() else { return false }
                show(raceSystem, target)
                return true
            },
            userFocusForWindow: { $0 == 80 ? telegram : nil })
        guard let raceBefore = observe(raceHost, "write hello in My Note",
                                       "the restore-race fixture has a native tree") else { return }
        expect(raceHost.writeText("hello", into: at(1, raceBefore), snapshotID: raceBefore.id, replace: false)
               && raceBody.value == "hello" && raceRestores == [70, 80]
               && raceSystem.foregroundWindowValue == telegram,
               "user input during restoration wins with its exact window")

        // Text in the field is kept unless the plan said to replace it.
        for (replace, wanted) in [(true, "hello"), (false, "existing draft hello")] {
            let (fieldSystem, fieldTransport) = notesWorld()
            let note = NotesField("existing draft ")
            let fieldHost = makeRoutedHost(
                system: fieldSystem, transport: fieldTransport,
                nativeSnapshot: { _, _, _, _ in makeNative(note.value, bodyLabel: replace ? "Body" : nil) },
                nativeWrite: { next, prior, _, _ in note.write(next, over: prior) })
            guard let seen = observe(fieldHost, "write hello in My Note", "the fixture has a native tree")
            else { return }
            expect(fieldHost.writeText("hello", into: at(1, seen), snapshotID: seen.id, replace: replace)
                   && note.value == wanted, "replace: \(replace) leaves “\(wanted)”, got “\(note.value)”")
            guard let again = reobserve(fieldHost, "the written field can be re-observed") else { return }
            // The app changes the field after the look: the write refuses.
            note.value = "typed by the user"
            expect(!fieldHost.writeText("bye", into: at(1, again), snapshotID: again.id, replace: replace)
                   && note.value == "typed by the user" && fieldHost.actionFailureReason != nil,
                   "a write never lands on text it has not seen")
            fieldHost.endActionInputSession()
        }

        favoritesSelected = false
        let (unknownSystem, unknownTransport) = notesWorld()
        var unknownRestores: [Int] = []
        let unknownHost = makeRoutedHost(
            system: unknownSystem, transport: unknownTransport,
            nativeSnapshot: { _, _, _, _ in makeNative() },
            nativePress: { _, _, _ in
                favoritesSelected = true
                show(unknownSystem, notesWindow)
                return false
            },
            restoreForeground: { target, allowed in
                guard allowed() else { return false }
                unknownRestores.append(target.windowID)
                show(unknownSystem, target)
                return true
            })
        guard let unknownBefore = observe(unknownHost, "open Favorites",
                                          "the uncertain-readback fixture has a native tree") else { return }
        expect(unknownHost.pressElement(at(2, unknownBefore), snapshotID: unknownBefore.id) == .failed
               && unknownRestores == [70] && unknownSystem.foregroundWindowValue?.windowID == 70
               && unknownHost.actionFailureReason != nil,
               "failed native readback restores focus and forbids retry")

        let (readySystem, readyTransport) = notesWorld()
        readyTransport.responses["get_window_state"] = unresolved
        var readyReads = 0
        let readyHost = makeRoutedHost(
            system: readySystem, transport: readyTransport,
            nativeSnapshot: { _, _, _, _ in
                readyReads += 1
                return readyReads == 1 ? makeNative() : nil
            })
        readyHost.beginActionInputSession(command: "read My Note")
        _ = readyHost.openApp(named: "Notes")
        expect(readyHost.frontmostApp()?.bundleID == notesID
               && readyHost.frontmostApp()?.bundleID == notesID && readyReads == 1,
               "an exact native AX route stays pinned without Cua priming")

        let (primeSystem, primeTransport) = notesWorld()
        primeTransport.freshWindowSnapshots = false
        primeTransport.responses["list_windows"] = ["windows": [cuaWindow(
            pid: 500, id: 9, title: "My Note", z: 10, origin: CGPoint(x: 100, y: 200), onCurrentSpace: false)]]
        primeTransport.responses["get_window_state"] = unresolved
        let primeHost = makeRoutedHost(system: primeSystem, transport: primeTransport)
        primeHost.beginActionInputSession(command: "read My Note in Notes")
        _ = primeHost.openApp(named: "Notes")
        expect(primeHost.frontmostApp()?.bundleID == notesID && primeHost.actionFailureReason == nil,
               "an unresolved AX tree keeps the route without priming")
        expect(primeSystem.frontmost?.bundleID == "com.mitchellh.ghostty"
               && primeTransport.callCount("bring_to_front") == 0,
               "an unresolved AX tree never activates the target")

        let coldSystem = FakeActionHost()
        show(coldSystem, ghostty)
        let coldTransport = FakeCuaTransport()
        coldTransport.responses["list_apps"] = ["apps": [[
            "name": "Notes", "bundle_id": notesID, "pid": 0, "running": false, "active": false,
        ]]]
        coldTransport.responses["list_windows"] = ["windows": []]
        var launches = 0
        let coldHost = makeRoutedHost(system: coldSystem, transport: coldTransport, launchHidden: { _ in
            launches += 1
            return (500, notesID)
        })
        coldHost.beginActionInputSession(command: "add milk to Notes")
        expect(coldHost.openApp(named: "Notes") == nil && launches == 1,
               "a cold inactive launch still needs an exact routed window")
    }

    private static func testForegroundFallback() {
        let foreground = FakeActionHost()
        foreground.appsByName["Safari"] = ("Safari", "com.apple.Safari")
        let fallback = BackgroundRoutingActionHost(
            system: foreground, transport: FakeCuaTransport(), backgroundEnabled: { false })
        fallback.beginActionInputSession(command: "open Safari")
        expect(fallback.openApp(named: "Safari") == "Safari"
               && foreground.frontmost?.bundleID == "com.apple.Safari",
               "openApp falls back to the foreground system host when background routing is disabled")
    }

    private static func testSystemProfile() {
        let profileURL = scratchFile("action-profile", "profile.json")
        let profile = SystemProfile(
            generatedAt: 12345, defaultBrowser: "Arc", defaultTerminal: "Ghostty", defaultEditor: "Cursor",
            installedCLIs: ["git", "gh", "uv"], codingAgents: ["claude", "pi"], projectDirs: ["~/Code/Velora"])
        SystemProfile.saveToDisk(profile, to: profileURL)
        expect(SystemProfile.loadFromDisk(at: profileURL) == profile
               && profile.promptSummary.contains("browser=Arc")
               && profile.promptSummary.contains("coding_agents=claude,pi"),
               "SystemProfile persists to disk and formats compact prompt summary")
    }
}
#endif
