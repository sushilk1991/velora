// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation
import SwiftUI

/// The Modes studio: templates, autosave, Revert, moving apps and sites
/// between modes, shortcut refusals, the notifications other panes listen
/// for, and the canvas holding still as Cleanup changes.
///
/// Every model here is built on a scratch folder with its default-mode and
/// reserved-hotkey closures injected, so nothing touches `AppConfig.shared`.
extension Selftest {

    static func testModesStudio() {
        testModeTemplates()
        testModesCanvasHoldsStill()
        testModesAutosave()
        testModesInvalidDraftAndRevert()
        testModesMoveAppsAndSites()
        testModesShortcutRules()
        testModesNotifications()
        testModesKeepWhatTheUIDoesNotEdit()
        testModesAppendExample()
        testModesAppendExampleKeepsParkedDraft()
        testModesNameCommitsOnlyOnCommit()
        testModesDefaultAndAddRuleHelpers()
        testModesRuleChipDisplay()
    }

    // MARK: - Fixtures

    /// A scratch modes folder holding `files`, stem → JSON.
    private static func studioFolder(_ files: [String: String]) -> URL {
        let url = scratchDirectory("modes-studio")
        for (stem, json) in files {
            try! Data(json.utf8).write(to: url.appendingPathComponent("\(stem).json"))
        }
        return url
    }

    private static func studioJSON(
        _ name: String, prompt: String = "", formatting: String = "light",
        apps: [String] = [], sites: [String] = [], extra: String = ""
    ) -> String {
        let list: ([String]) -> String = { "[" + $0.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        return #"{"name":"\#(name)","prompt":"\#(prompt)","formatting":"\#(formatting)","apps":\#(list(apps)),"sites":\#(list(sites)),"vocabulary":[],"replacements":{}\#(extra)}"#
    }

    /// The model on `directory` with the mode named `select` open.
    private static func studioModel(
        _ directory: URL, select: String? = nil, delay: TimeInterval = 3600,
        defaultName: StudioBox<String> = StudioBox("Default"), reserved: [(name: String, hotkey: Hotkey)] = []
    ) -> ModesViewModel {
        let vm = ModesViewModel(
            supervisor: nil, directory: directory, packagedDirectory: nil, autosaveDelay: delay,
            readDefaultMode: { defaultName.value }, writeDefaultMode: { defaultName.value = $0 },
            reservedHotkeys: { reserved })
        if let select { vm.requestSelect(studioID(vm, select)) }
        return vm
    }

    private final class StudioBox<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private static func studioRead(_ directory: URL, _ stem: String) -> [String: Any]? {
        (try? Data(contentsOf: directory.appendingPathComponent("\(stem).json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func studioBytes(_ directory: URL, _ stem: String) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent("\(stem).json"))
    }

    /// Writes `json` over `stem`.json as another app would, and returns its bytes.
    private static func studioForeignEdit(_ directory: URL, _ stem: String, _ json: String) -> Data {
        let data = Data(json.utf8)
        try! data.write(to: directory.appendingPathComponent("\(stem).json"))
        return data
    }

    private static func studioID(_ vm: ModesViewModel, _ name: String) -> String? {
        vm.modes.first { $0.name == name }?.id
    }

    /// Counts `.veloraModesChanged` and collects `.veloraModeRenamed` payloads until `body` returns.
    private static func studioObserving(_ body: (_ changed: () -> Int, _ renames: () -> [[String: String]]) -> Void) {
        var changed = 0
        var renames: [[String: String]] = []
        let center = NotificationCenter.default
        let tokens = [
            center.addObserver(forName: .veloraModesChanged, object: nil, queue: nil) { _ in changed += 1 },
            center.addObserver(forName: .veloraModeRenamed, object: nil, queue: nil) {
                renames.append(($0.userInfo as? [String: String]) ?? [:])
            },
        ]
        defer { tokens.forEach(center.removeObserver) }
        body({ changed }, { renames })
    }

    // MARK: - Templates and the canvas

    private static func testModeTemplates() {
        let titles = ModeTemplate.all.map(\.title)
        expect(titles == ["Blank", "Note", "Email", "Work chat", "Texting", "Prompt / Agent"],
               "the template chooser offers exactly six templates (\(titles))")
        expect(ModeTemplate.all.allSatisfy { $0.mode.apps.isEmpty && $0.mode.sites.isEmpty && $0.mode.shortcut == nil },
               "no template claims an app, a site or a shortcut")
        expect(ModeTemplate.all.allSatisfy { !$0.mode.prompt.isEmpty && $0.mode.prompt.count < 400 },
               "every template carries a short prompt")
        let agent = ModeTemplate.all.last!.mode
        expect(agent.kind == "agent" && agent.option("instruction") && agent.option("exact_identifiers"),
               "Prompt / Agent is an agent mode with its switches on")
        expect(ModeTemplate.all[3].mode.kind == "message" && ModeTemplate.all[4].mode.tone == "casual",
               "Work chat and Texting are message modes, Texting casual")
        let words = ModeTemplate.all.flatMap { [$0.title, $0.summary, $0.mode.name] }
            + Mode.kinds.map {
                Mode(name: "", prompt: "", formatting: "light", apps: [], vocabulary: [], replacements: [], kind: $0).kindLabel
            }
        expect(!words.contains { $0.localizedCaseInsensitiveContains("rewrite") }, "the studio never calls cleanup a rewrite")

        // Each template becomes an unsaved, unassigned mode that autosave then writes.
        let vm = studioModel(studioFolder([:]))
        for template in ModeTemplate.all {
            vm.create(from: template.mode, sample: template.sample)
            expect(vm.draft.kind == template.mode.kind && vm.draft.formatting == template.mode.formatting
                       && vm.draft.apps.isEmpty && vm.previewInput == template.sample && vm.isDirty,
                   "\(template.title) opens as an unsaved \(template.mode.kind) mode")
        }
        expect(vm.flush(), "the last template's mode saves")
        let names = vm.modes.map(\.name)
        expect(Set(names).count == names.count && names.count == ModeTemplate.all.count,
               "six templates make six distinct modes (\(names))")
    }

    private static func testModesCanvasHoldsStill() {
        let vm = studioModel(studioFolder([
            "a": studioJSON("Alpha", prompt: "Keep my words.", formatting: "full", apps: ["com.apple.Notes"]),
        ]), select: "Alpha")
        func height<V: View>(_ view: V) -> CGFloat {
            let host = NSHostingView(rootView: view.frame(width: 640))
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 4000)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        var instructions: [String: CGFloat] = [:]
        var canvas: [String: CGFloat] = [:]
        for level in ["off", "light", "full"] {
            vm.draft.formatting = level
            instructions[level] = height(ModeInstructionsCard(vm: vm))
            canvas[level] = height(ModeCards(vm: vm))
        }
        expect(Set(instructions.values).count == 1 && (instructions["off"] ?? 0) > 100,
               "the Instructions card is as tall with Cleanup Off as Light or Full (\(instructions))")
        expect(Set(canvas.values).count == 1, "the whole canvas keeps its height across Cleanup levels (\(canvas))")

        // Switching the kind adds switches only for kinds that use them, and
        // that is the one change in height the canvas is allowed.
        vm.draft.formatting = "full"
        let plain = height(ModeCards(vm: vm))
        vm.draft.kind = "agent"
        let agent = height(ModeCards(vm: vm))
        vm.draft.formatting = "off"
        expect(agent > plain && height(ModeCards(vm: vm)) == agent,
               "an agent mode's three switches add height, Off or not (\(plain) → \(agent))")
    }

    // MARK: - Autosave, invalid drafts and Revert

    private static func testModesAutosave() {
        let directory = studioFolder(["a": studioJSON("Alpha", prompt: "First"), "b": studioJSON("Beta", prompt: "Second")])
        let vm = studioModel(directory, select: "Alpha", delay: 0.15)
        func prompt(_ stem: String) -> String? { studioRead(directory, stem)?["prompt"] as? String }
        vm.draft.prompt = "Typed once"
        expect(prompt("a") == "First", "typing doesn't write on every keystroke")
        settle(0.07)
        vm.draft.prompt = "Typed twice"
        settle(0.12)
        expect(prompt("a") == "First", "another keystroke restarts the wait")
        expect(waitUntil(timeout: 1) { prompt("a") == "Typed twice" }, "the edit is written once typing pauses")
        expect(!vm.isDirty && vm.justSaved && vm.saveError == nil, "the pane then shows Saved")

        // Switching modes doesn't wait for the timer.
        let slow = studioModel(directory, select: "Alpha")
        slow.draft.prompt = "Saved by the switch"
        expect(slow.requestSelect(studioID(slow, "Beta")) && prompt("a") == "Saved by the switch" && slow.selectedName == "Beta",
               "opening another mode saves the edit first")

        // The timer's save is the stamp-guarded one: a file changed by
        // another app since it was read is refused, not overwritten.
        slow.draft.prompt = "Mine"
        let foreign = studioForeignEdit(directory, "b", studioJSON("Beta", prompt: "Someone else's"))
        expect(!slow.flush() && slow.saveError?.contains("changed by another app") == true
                   && studioBytes(directory, "b") == foreign,
               "autosave refuses to overwrite a file another app changed")
        slow.revert()
        expect(slow.draft.prompt == "Someone else's" && slow.saveError == nil && !slow.isDirty,
               "Revert then loads the other app's version")
        slow.draft.prompt = "Pending at close"
        expect(slow.requestLeave {} && prompt("b") == "Pending at close", "leaving the pane saves what the timer hadn't")
    }

    private static func testModesInvalidDraftAndRevert() {
        let directory = studioFolder(["a": studioJSON("Alpha", prompt: "First"), "b": studioJSON("Beta", prompt: "Second")])
        let vm = studioModel(directory, select: "Alpha")
        let before = studioBytes(directory, "a")
        vm.draft.name = "  "
        expect(!vm.flush() && vm.saveError == "Give the mode a name." && studioBytes(directory, "a") == before,
               "an empty name is not saved, and the line says why")
        expect(!vm.requestSelect(studioID(vm, "Beta")) && vm.selectedName != "Beta" && vm.draft.name == "  ",
               "a draft that can't be saved holds the editor, with the text intact")
        vm.draft.name = "Beta"
        expect(!vm.flush() && vm.saveError != nil && vm.draft.name == "Beta",
               "a name another mode has is refused too, and the draft stays")
        vm.draft.name = "Alpha two"
        vm.draft.prompt = "Edited"
        expect(vm.flush() && studioRead(directory, "alpha-two")?["name"] as? String == "Alpha two"
                   && studioRead(directory, "a") == nil && vm.saveError == nil,
               "fixing the name lets the same draft save")

        // Revert restores the mode as it was opened, and writes it back.
        vm.requestSelect(studioID(vm, "Beta"))
        expect(!vm.canRevert, "an untouched mode has nothing to revert")
        vm.draft.prompt = "Changed"
        vm.draft.formatting = "off"
        vm.draft.tone = "formal"
        vm.draft.examples = [Mode.Example(input: "a", output: "b")]
        expect(vm.canRevert, "an edited mode can be reverted")
        vm.revert()
        expect(vm.draft.prompt == "Second" && vm.draft.formatting == "light" && vm.draft.tone == "neutral"
                   && vm.draft.examples.isEmpty && !vm.isDirty && studioRead(directory, "b")?["prompt"] as? String == "Second",
               "Revert puts the whole mode back as it was opened")
    }

    // MARK: - Moving apps and sites, shortcuts

    private static func testModesMoveAppsAndSites() {
        let directory = studioFolder(["a": studioJSON("Alpha", apps: ["com.apple.Safari"], sites: ["github.com"]),
                                      "b": studioJSON("Beta")])
        let vm = studioModel(directory, select: "Beta")
        func list(_ stem: String, _ key: String) -> [String]? { studioRead(directory, stem)?[key] as? [String] }
        expect(vm.owner(ofApp: "com.apple.Safari") == "Alpha" && vm.owner(ofSite: "https://www.GitHub.com/") == "Alpha"
                   && vm.owner(ofApp: "com.apple.Notes") == nil,
               "the popover can say which mode an app or site is in now")
        expect(vm.assign(app: "com.apple.Safari"), "an app another mode has can be added here")
        expect(vm.draft.apps == ["com.apple.Safari"] && vm.moveNote == "Moved Safari here from “Alpha”."
                   && list("a", "apps")?.isEmpty == true,
               "adding it moves it and says so in one line (\(vm.moveNote ?? "no note"))")
        expect(vm.assign(site: "HTTPS://www.GitHub.com/?tab=repos#top") && vm.draft.sites == ["github.com"]
                   && list("a", "sites")?.isEmpty == true,
               "a typed URL is stored normalized and leaves the mode that had it")
        expect(!vm.assign(site: "github.com") && !vm.assign(site: "   "), "a site already here, or a blank one, is not added")
        expect(vm.flush() && list("b", "sites") == ["github.com"] && list("b", "apps") == ["com.apple.Safari"],
               "the new mode's file keeps both")
        vm.remove(app: "com.apple.Safari")
        vm.remove(site: "github.com")
        expect(vm.draft.apps.isEmpty && vm.draft.sites.isEmpty && vm.moveNote == nil, "chips remove again")

        // The other mode's file is rewritten through the same stamp check: one
        // another app changed is not overwritten, and nothing moves.
        let guarded = studioFolder(["a": studioJSON("Alpha", apps: ["com.apple.Mail"]), "b": studioJSON("Beta")])
        let other = studioModel(guarded, select: "Beta")
        let foreign = studioForeignEdit(guarded, "a", studioJSON("Alpha", prompt: "Edited elsewhere", apps: ["com.apple.Mail"]))
        expect(!other.assign(app: "com.apple.Mail") && other.draft.apps.isEmpty && other.saveError != nil
                   && studioBytes(guarded, "a") == foreign,
               "a mode file another app changed is never overwritten to move an app")
    }

    private static func testModesShortcutRules() {
        func control(_ key: Int64) -> Hotkey {
            Hotkey(keyCode: key, modifiers: CGEventFlags.maskControl.rawValue, isModifierOnly: false)
        }
        let (ctrl1, ctrl2, ctrl3) = (control(18), control(19), control(20))
        let rightOption = Hotkey(keyCode: 61, modifiers: CGEventFlags.maskAlternate.rawValue, isModifierOnly: true)
        let directory = studioFolder(["a": studioJSON("Alpha", extra: #","shortcut":"ctrl+key18""#), "b": studioJSON("Beta")])
        let vm = studioModel(directory, select: "Beta", reserved: [(name: "Dictation", hotkey: ctrl3)])
        expect(!vm.setShortcut(ctrl1) && vm.shortcutNote == "⌃1 already starts “Alpha”." && vm.draft.shortcut == nil,
               "a shortcut another mode uses is refused with one line (\(vm.shortcutNote ?? "no note"))")
        expect(!vm.setShortcut(ctrl3) && vm.shortcutNote?.contains("Dictation") == true && vm.draft.shortcut == nil,
               "a Velora shortcut is refused too (\(vm.shortcutNote ?? "no note"))")
        expect(!vm.setShortcut(rightOption) && vm.draft.shortcut == nil && vm.shortcutNote != nil,
               "a bare modifier can't start a mode")
        expect(vm.setShortcut(ctrl2) && vm.draft.shortcut == ctrl2.modeShortcutString && vm.shortcutNote == nil,
               "a free shortcut is taken")
        expect(vm.flush() && studioRead(directory, "b")?["shortcut"] as? String == "ctrl+key19", "and saved to the mode's file")
        expect(vm.setShortcut(ctrl2), "a mode keeps its own shortcut when it is set again")
        expect(vm.setShortcut(nil) && vm.draft.shortcut == nil, "Clear removes the shortcut")
        vm.requestSelect(studioID(vm, "Alpha"))
        expect(vm.shortcutRefusal(ctrl1) == nil, "Alpha may record its own shortcut again")
        vm.duplicate()
        expect(vm.draft.shortcut == nil && vm.draft.apps.isEmpty && vm.draft.name == "Alpha Copy",
               "Duplicate copies the writing settings, not the shortcut")
    }

    // MARK: - Notifications, and what the studio doesn't edit

    private static func testModesNotifications() {
        let name = StudioBox("Alpha")
        let vm = studioModel(studioFolder(["a": studioJSON("Alpha", prompt: "First")]), select: "Alpha", defaultName: name)
        studioObserving { changed, renames in
            vm.draft.prompt = "Second"
            expect(vm.flush() && changed() == 1 && renames().isEmpty, "a save posts .veloraModesChanged, and no rename")
            vm.draft.name = "Gamma"
            expect(vm.flush() && renames() == [["from": "Alpha", "to": "Gamma"]],
                   "a rename posts .veloraModeRenamed with the old and new name (\(renames()))")
            expect(name.value == "Gamma", "renaming the default mode keeps it the default")
            vm.create(from: ModeTemplate.all[0].mode)
            let beforeDelete = changed()
            vm.flush()
            vm.delete()
            expect(changed() >= beforeDelete + 2 && !vm.modes.contains { $0.name == "New mode" },
                   "saving and deleting a mode post .veloraModesChanged")
        }
    }

    private static func testModesKeepWhatTheUIDoesNotEdit() {
        let directory = studioFolder([
            "a": #"{"name":"Alpha","prompt":"Keep","formatting":"light","apps":[],"vocabulary":["Kubernetes","Velora"],"replacements":{"cloud code":"Claude Code"},"steps":["replacements","spoken_commands"]}"#,
        ])
        let vm = studioModel(directory, select: "Alpha")
        expect(vm.draft.vocabulary == ["Kubernetes", "Velora"] && vm.draft.replacements.count == 1
                   && vm.draft.steps == ["replacements", "spoken_commands"],
               "a mode with words, replacements and steps opens with all three")
        vm.draft.examples = [Mode.Example(input: "  ", output: ""), Mode.Example(input: "send it tomorrow", output: "Send it tomorrow.")]
        vm.draft.tone = "formal"
        vm.draft.options = ["instruction": true, "literal_symbols": false]
        vm.draft.contextClipboard = true
        vm.draft.autoSend = true
        expect(vm.flush(), "an edit saves")
        let file = studioRead(directory, "a")
        expect((file?["vocabulary"] as? [String]) == ["Kubernetes", "Velora"]
                   && (file?["replacements"] as? [String: String]) == ["cloud code": "Claude Code"]
                   && (file?["steps"] as? [String]) == ["replacements", "spoken_commands"],
               "saving keeps the words, replacements and steps the studio has no editor for")
        expect((file?["examples"] as? [[String: String]])?.count == 1 && file?["tone"] as? String == "formal"
                   && file?["auto_send"] as? Bool == true,
               "a blank example row is dropped on save, the rest is kept (\(String(describing: file?["examples"])))")
        expect(vm.draft.examples.count == 1 || vm.draft.examples.count == 2, "the draft still has what was typed")
        vm.draft.examples = (0..<9).map { Mode.Example(input: "in \($0)", output: "out \($0)") }
        expect(vm.draftValidationError != nil && !vm.flush(), "more than eight examples can't be saved")
        vm.revert()
    }

    // MARK: - History's "Save as example"

    private static func testModesAppendExample() {
        let directory = studioFolder(["a": studioJSON("Alpha", prompt: "First", apps: ["com.example.Tool"])])
        func append(_ said: String, _ wanted: String, to mode: String) -> Result<Void, Error> {
            ModesViewModel.appendExample(said: said, wanted: wanted, toMode: mode, in: directory)
        }
        /// `append` fails, with `reason` in its message when given.
        func refused(_ said: String, _ wanted: String, to mode: String, _ reason: String?, _ label: String) {
            if case .failure(let error) = append(said, wanted, to: mode) {
                expect(reason.map(error.localizedDescription.contains) ?? true, "\(label) (\(error.localizedDescription))")
            } else {
                expect(false, label)
            }
        }
        studioObserving { changed, _ in
            let saved = append(" send it friday ", "Send it Friday.", to: "alpha")
            let file = studioRead(directory, "a")
            expect((try? saved.get()) != nil && changed() >= 1
                       && (file?["examples"] as? [[String: String]]) == [["input": "send it friday", "output": "Send it Friday."]]
                       && file?["prompt"] as? String == "First" && (file?["apps"] as? [String]) == ["com.example.Tool"],
                   "Save as example appends to the mode's file and posts .veloraModesChanged, leaving the rest alone")
        }
        refused("send it friday", "Send it Friday.", to: "Alpha", "already has this example", "a repeat is refused, readably")
        for number in 0..<7 {
            _ = append("in \(number)", "out \(number)", to: "Alpha")
        }
        refused("one more", "One more.", to: "Alpha", "8 examples", "the eighth-example cap says so")
        expect((studioRead(directory, "a")?["examples"] as? [Any])?.count == 8, "the file holds eight")
        refused("x", "y", to: "Missing", nil, "an unknown mode is refused")
    }

    /// Save as example edits the file's examples and nothing else: a draft
    /// parked when the pane closed (one that couldn't autosave) stays parked,
    /// unsaved, and gains the example too so neither copy drops it.
    private static func testModesAppendExampleKeepsParkedDraft() {
        let directory = studioFolder(["a": studioJSON("Alpha", prompt: "First"), "b": studioJSON("Beta", prompt: "Second")])
        _ = ModesViewModel.settleBeforeQuit(open: nil, ask: { _ in .dontSave })
        let editor = studioModel(directory, select: "Alpha")
        editor.draft.prompt = "Half typed"
        editor.draft.name = " "
        editor.park()
        expect(ModesViewModel.unsavedModeName(open: nil) == "Alpha", "an unsavable draft is parked")

        let other = ModesViewModel.appendExample(said: "x", wanted: "y", toMode: "Beta", in: directory)
        expect((try? other.get()) != nil && ModesViewModel.unsavedModeName(open: nil) == "Alpha",
               "saving an example to another mode leaves the parked draft parked")
        let saved = ModesViewModel.appendExample(said: "hi sam", wanted: "Hi Sam,", toMode: "Alpha", in: directory)
        let file = studioRead(directory, "a")
        expect((try? saved.get()) != nil && (file?["examples"] as? [[String: String]])?.count == 1
                   && file?["prompt"] as? String == "First" && file?["name"] as? String == "Alpha",
               "the example reaches the file, and the half-typed edit does not")
        expect(ModesViewModel.unsavedModeName(open: nil) == "Alpha", "the parked draft still holds Quit and the update")
        let back = studioModel(directory)
        expect(back.draft.prompt == "Half typed" && back.draft.name == " " && back.isDirty
                   && back.draft.examples.map(\.input) == ["hi sam"] && back.saveError == nil,
               "reopening gives back the edit, with the new example in it (\(back.draft.examples.map(\.input)))")
        back.draft.name = "Alpha"
        expect(back.flush() && studioRead(directory, "a")?["prompt"] as? String == "Half typed"
                   && (studioRead(directory, "a")?["examples"] as? [[String: String]])?.count == 1,
               "saving the restored draft keeps the example and is not refused as a changed file")
        _ = ModesViewModel.settleBeforeQuit(open: nil, ask: { _ in .dontSave })
    }

    /// A name is committed on Return, blur or a flush; the timer saves the
    /// other fields and leaves a half-typed name pending.
    private static func testModesNameCommitsOnlyOnCommit() {
        let directory = studioFolder(["a": studioJSON("Alpha", prompt: "First")])
        let name = StudioBox("Alpha")
        let vm = studioModel(directory, select: "Alpha", delay: 0.1, defaultName: name)
        func saved(_ key: String, _ stem: String = "a") -> String? { studioRead(directory, stem)?[key] as? String }
        studioObserving { _, renames in
            vm.draft.name = "Alp"
            vm.draft.prompt = "Second"
            expect(waitUntil(timeout: 1) { saved("prompt") == "Second" }, "the timer saves the other fields")
            expect(saved("name") == "Alpha" && renames().isEmpty && name.value == "Alpha" && vm.draft.name == "Alp",
                   "a half-typed name is neither written nor announced, and stays in the field")
            expect(vm.isDirty && !vm.justSaved, "the pane does not claim Saved while a name is pending")
            settle(0.3)  // three more autosave ticks
            expect(saved("name") == "Alpha" && renames().isEmpty, "later ticks leave the name alone too")
            vm.revert()
            expect(vm.draft.name == "Alpha" && !vm.isDirty && renames().isEmpty && saved("name") == "Alpha",
                   "Revert restores the saved name without a rename")
            vm.draft.name = "Alpine"
            expect(vm.flush() && saved("name", "alpine") == "Alpine" && renames() == [["from": "Alpha", "to": "Alpine"]]
                       && name.value == "Alpine",
                   "a flush commits the name once: one rename, default follows")
            expect(!vm.isDirty && vm.draft.name == "Alpine", "and the pane is clean")
        }
    }

    // MARK: - Default mode and the add-app-or-site list

    /// An app without an icon gets initials and a hue that never change; a long
    /// rule list shows installed apps first and eight chips until expanded,
    /// without reordering what the mode stores.
    private static func testModesRuleChipDisplay() {
        let names = [
            "Visual Studio Code": "VS", "Cursor": "Cu", "IntelliJ IDEA": "IJ", "PyCharm CE": "PC",
            "WebStorm": "WS", "Xcode": "Xc", "Sublime Text 3": "ST",
        ]
        for (name, initials) in names {
            expect(AppMonogram(name: name).initials == initials, "\(name) is drawn as \(initials) (\(AppMonogram(name: name).initials))")
        }
        let cursor = AppMonogram(name: "Cursor")
        expect(cursor == AppMonogram(name: "Cursor") && AppMonogram(name: "cursor").hue == cursor.hue,
               "a monogram is the same every time, whatever the case of the name")
        expect(Int((cursor.hue * 360).rounded()) == 279 && Int((AppMonogram(name: "Xcode").hue * 360).rounded()) == 222,
               "the hue comes from a fixed hash of the name, not a per-launch one")
        expect(names.keys.allSatisfy { (0..<1).contains(AppMonogram(name: $0).hue) }, "every hue is a valid hue")

        let apps = (1...12).map { "com.example.app\($0)" }
        let sites = ["a.com", "b.com", "c.com", "d.com", "e.com"]
        let installed: Set<String> = ["com.example.app4", "com.example.app9"]
        let items = ModesRuleChips.ordered(apps: apps, sites: sites, isInstalled: { installed.contains($0) })
        expect(items.count == 17, "no rule is dropped from the display")
        expect(Array(items.prefix(2)) == [.app("com.example.app4"), .app("com.example.app9")], "apps with an icon here come first")
        expect(Array(items.dropFirst(2).prefix(3)) == [.app("com.example.app1"), .app("com.example.app2"), .app("com.example.app3")],
               "the rest keep the mode's own order")
        expect(Array(items.suffix(5)) == sites.map { .site($0) }, "websites follow the apps in order")
        let collapsed = ModesRuleChips.visible(items, expanded: false)
        expect(collapsed.shown.count == 8 && collapsed.hidden == 9, "17 rules show 8 chips and \"+ 9 more\"")
        let open = ModesRuleChips.visible(items, expanded: true)
        expect(open.shown.count == 17 && open.hidden == 0, "expanding shows every rule")
        let few = ModesRuleChips.visible(Array(items.prefix(8)), expanded: false)
        expect(few.shown.count == 8 && few.hidden == 0, "eight rules need no \"more\" chip")
        expect(apps == (1...12).map { "com.example.app\($0)" }, "display order never touches the stored list")
    }

    private static func testModesDefaultAndAddRuleHelpers() {
        let name = StudioBox("Alpha")
        let vm = studioModel(studioFolder(["a": studioJSON("Alpha"), "b": studioJSON("Beta")]), select: "Beta", defaultName: name)
        expect(!vm.isDefaultMode, "Beta isn't the default")
        vm.setAsDefault()
        expect(name.value == "Beta" && vm.isDefaultMode && vm.defaultModeName == "Beta",
               "Set as default writes through the injected setting, never AppConfig.shared")

        let apps = [CatalogApp(bundleID: "com.apple.Safari", name: "Safari"),
                    CatalogApp(bundleID: "com.google.Chrome", name: "Google Chrome"),
                    CatalogApp(bundleID: "com.apple.Notes", name: "Notes")]
        expect(ModesAppCatalog.matching(apps, query: "").count == 3
                   && ModesAppCatalog.matching(apps, query: "no").map(\.name) == ["Notes"]
                   && ModesAppCatalog.matching(apps, query: "chrome").map(\.name) == ["Google Chrome"]
                   && ModesAppCatalog.matching(apps, query: "com.apple").count == 2,
               "the search finds apps by name or bundle ID")
        expect(ModesAppCatalog.website(from: "https://www.GitHub.com/pulls?x=1", appMatches: 0) == "github.com/pulls"
                   && ModesAppCatalog.website(from: "linear.app", appMatches: 2) == "linear.app"
                   && ModesAppCatalog.website(from: "gmail", appMatches: 0) == "gmail"
                   && ModesAppCatalog.website(from: "notes", appMatches: 1) == nil,
               "typed text becomes a website rule, shown normalized before it is added")
        expect(ModesAppCatalog.bundleID(from: "com.example.App") == "com.example.App"
                   && ModesAppCatalog.bundleID(from: "github.com") == nil
                   && ModesAppCatalog.bundleID(from: "a.b.c/d") == nil,
               "a pasted bundle ID is recognised, a plain domain is not")
    }
}
#endif
