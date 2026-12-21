// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation
import SwiftUI

/// The one-window shell's own logic: the sidebar footer (engine line and
/// updater line), the menubar and main menu after the cuts, and Meetings'
/// notes-prompt page. Pane order, shortcuts and ↑/↓ live in
/// `testShellNavigation`, `testShellMenuRouting` and `testSidebarArrowKeys`.
extension Selftest {

    static func testShellFooterAndMenus() {
        testSidebarUpdateState()
        testEngineDownloadPercent()
        testStatusMenuAfterCuts()
        testMainMenuTargets()
        testMeetingNotesPromptState()
        testMeetingPassagesCard()
        testHistorySaveAsExample()
    }

    /// The updater line is one function of the settings model's mirrors:
    /// an installer step outranks a found release, which outranks the last
    /// check's caption.
    private static func testSidebarUpdateState() {
        let release = UpdateChecker.Release(
            version: "9.9.9", page: URL(string: "https://example.invalid/r")!, notes: "", publishedAt: nil, asset: nil)
        let upToDate = SettingsModel.statusAfterSuccessfulUpdateCheck(
            availableUpdate: nil, currentVersion: VeloraAppInfo.shortVersion)
        func make(
            _ installer: UpdateInstaller.State = .idle, available: UpdateChecker.Update? = nil, status: String? = nil
        ) -> SidebarUpdate {
            SidebarUpdate.make(installer: installer, available: available, checkStatus: status)
        }
        expect(make() == .upToDate && make(status: upToDate) == .upToDate, "no update and no failed check read Up to date")
        expect(make(status: SidebarUpdate.checkingStatus) == .checking, "a running check reads Checking…")
        expect(make(available: release) == .available(version: "9.9.9")
                   && SidebarUpdate.available(version: "9.9.9").title == "Update available — Install",
               "a found release reads Update available — Install")
        expect(make(.downloading(version: "9.9.9", progress: 0.426), available: release) == .downloading(percent: 43),
               "a download outranks the release it fetches, in whole percent")
        expect(make(.downloading(version: "9.9.9", progress: 1.0)) == .downloading(percent: 99),
               "a download never reads 100% before it is verified")
        expect(make(.verifying(version: "9.9.9")) == .verifying && make(.ready(version: "9.9.9")) == .ready(version: "9.9.9")
                   && make(.installing) == .installing,
               "verifying, ready and installing each have a line")
        expect(make(status: "Couldn't reach GitHub") == .failed("Couldn't reach GitHub"),
               "a failed check keeps its reason for the tooltip")
        expect(make(.failed("disk full"), available: release) == .available(version: "9.9.9"),
               "a failed install offers the release again")
    }

    private static func testEngineDownloadPercent() {
        let percent = EngineStatusLine.downloadPercent
        expect(percent("Downloading the speech model (1.6 GB): 42%") == 42, "the download percent is read from the engine's status")
        expect(percent("Downloading the language model: 100%") == 100 && percent("Downloading the speech model: 250%") == 100,
               "the download percent is capped at 100")
        expect(percent("Loading the speech model…") == nil && percent("Downloading the speech model…") == nil,
               "a status without a percentage is not a download figure")
    }

    /// The menubar menu after the cuts: no "Edit selected text", one update
    /// entry, and every item with an action reaches a method its target has.
    private static func testStatusMenuAfterCuts() {
        let controller = StatusItemController(history: HistoryStore(url: scratchFile("shell-menu", "history.sqlite3")))
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        func titles(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { [$0.title] + ($0.submenu.map(titles) ?? []) }
        }
        let all = titles(menu)
        expect(!all.contains("Edit selected text") && !all.contains("Edit Selected Text"),
               "the menubar menu no longer lists the Edit selected text presets (got \(all))")
        expect(all.filter { $0 == "Check for Updates…" }.count == 1,
               "the menubar menu carries exactly one Check for Updates… entry")
        expect(all.contains("Open Velora"), "the menubar menu opens the one window")
        func dangling(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item -> [String] in
                let dead = item.action.map { action in item.target.map { !$0.responds(to: action) } ?? false } ?? false
                return (dead ? [item.title] : []) + (item.submenu.map(dangling) ?? [])
            }
        }
        expect(dangling(menu).isEmpty, "no menubar item points at a method its target lacks (got \(dangling(menu)))")
        withExtendedLifetime(controller) {}
    }

    /// The main menu bar: every item aimed at the app delegate names a
    /// selector the delegate implements, so a cut feature leaves no dead row.
    private static func testMainMenuTargets() {
        let app = NSApplication.shared
        let saved = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer { (app.mainMenu, app.windowsMenu, app.helpMenu) = saved }
        let target = NSObject()
        MainMenu.install(target: target, hotkeys: [])
        func dead(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item -> [String] in
                let own = item.action.map { item.target === target && !AppDelegate.instancesRespond(to: $0) } ?? false
                return (own ? [item.title] : []) + (item.submenu.map(dead) ?? [])
            }
        }
        let deadItems = app.mainMenu.map(dead) ?? []
        expect(deadItems.isEmpty, "every main-menu item aimed at the app delegate has its method (dead: \(deadItems))")
        let items = app.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        let settings = items.first { $0.title == "Settings…" }
        expect(settings?.keyEquivalent == "," && settings?.keyEquivalentModifierMask == [.command]
                   && settings?.action == #selector(AppDelegate.menuOpenSettings),
               "Settings… opens on ⌘,")
        let titles = items.map(\.title)
        expect(!titles.contains("Edit Selected Text") && !titles.contains("Home"),
               "the main menu lists no cut presets and no Home pane (got \(titles))")
    }

    // MARK: - Meetings

    private static func testMeetingNotesPromptState() {
        expect(MeetingNotesPromptPage.stateTitle("") == "Default", "an empty notes prompt reads Default")
        if let template = MeetingNotesTemplate.allCases.first(where: { !$0.prompt.isEmpty }) {
            expect(MeetingNotesPromptPage.stateTitle(template.prompt) == template.title,
                   "a template's own prompt reads its name (\(template.title))")
        }
        expect(MeetingNotesPromptPage.stateTitle("Summarise in haiku.") == "Custom", "an edited prompt reads Custom")
    }

    /// The Passages card runs the question search the Ask card used
    /// (`MeetingIntelligenceModel.ask`, over `MeetingPassageSearch`) and shows
    /// the matches in place of its default passages; clearing the question
    /// restores them.
    private static func testMeetingPassagesCard() {
        let root = scratchDirectory("passages")
        let store = MeetingStore(url: root.appendingPathComponent("meetings.sqlite3"), filesRoot: root)
        let id = UUID().uuidString
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        store.insertProcessing(MeetingRecord(
            id: id, title: "Product review", startedAt: started,
            endedAt: started.addingTimeInterval(2_400), sourceApp: nil, status: .processing))
        store.appendSegment(MeetingSegment(
            meetingID: id, speaker: .me, chunkIndex: 0, startMs: 0, endMs: 30_000,
            text: "I will prepare the implementation plan."))
        store.appendSegment(MeetingSegment(
            meetingID: id, speaker: .them, chunkIndex: 0, startMs: 31_000, endMs: 60_000,
            text: "Please include the acceptance criteria."))
        store.complete(meetingID: id, notes: MeetingNotes(summary: "A plan."))
        guard let record = store.record(id: id) else {
            expect(false, "the passages fixture meeting is stored")
            return
        }
        let model = MeetingIntelligenceModel(store: store)
        model.load(record)
        expect(waitUntil { !model.loading }, "the passages fixture loads")
        let question = "acceptance criteria"
        model.ask(question)
        expect(waitUntil { !model.searching }
                   && model.answer.map(\.text) == MeetingPassageSearch.matches(question: question, record: record).map(\.text)
                   && model.answer.first?.text == "Please include the acceptance criteria.",
               "a question reaches the Ask card's passage search and returns its excerpts")
        model.ask("zebra")
        expect(waitUntil { !model.searching } && model.asked && model.answer.isEmpty,
               "a question with no match is an explicit no-answer")

        guard enableSwiftUIAccessibilityTree() else {
            print("  skip: Passages card render checks (process not trusted for Accessibility)")
            return
        }
        /// The card's accessibility labels and values, once all of `wanted` show.
        func texts(question typed: String, showing wanted: [String]) -> [String] {
            let hosting = NSHostingView(rootView: MeetingPassagesCard(
                intelligence: model, question: .constant(typed),
                playback: MeetingAudioPlayback(store: store), canSearch: true))
            let window = NSWindow(
                contentRect: NSRect(x: -3000, y: -3000, width: 600, height: 500),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            func walk(_ element: Any, depth: Int) -> [String] {
                guard depth < 20 else { return [] }
                let node = element as AnyObject
                let label = (node.accessibilityLabel?() ?? nil).map { [$0] } ?? []
                let read: (() -> Any?)? = node.accessibilityValue
                let value = (read?() as? String).map { [$0] } ?? []
                return (label + value).filter { !$0.isEmpty }
                    + ((node.accessibilityChildren?() ?? nil) ?? []).flatMap { walk($0, depth: depth + 1) }
            }
            var found: [String] = []
            waitUntil(timeout: 1) {
                found = walk(hosting, depth: 0)
                return wanted.allSatisfy(found.contains)
            }
            window.contentView = nil
            return found
        }
        model.ask(question)
        _ = waitUntil { !model.searching }
        let matching = ["Please include the acceptance criteria.", "Matching transcript passages"]
        let active = texts(question: question, showing: matching)
        expect(matching.allSatisfy(active.contains),
               "the Passages card shows the matching excerpts while a question is active (got \(active))")
        model.clearQuestion()
        if let first = record.segments.first {
            model.open([MeetingSourceReference(segment: first, revision: record.transcriptRevision)])
        }
        _ = waitUntil { !model.selectedSources.isEmpty }
        let passages = ["I will prepare the implementation plan.", "Show full transcript"]
        let restored = texts(question: "", showing: passages)
        expect(passages.allSatisfy(restored.contains) && !restored.contains("Matching transcript passages"),
               "clearing the question restores the default passages (got \(restored))")
        model.cancel()
    }

    /// History's "Save as example for <mode>" appends the entry's raw and
    /// final text to the mode it used, and says why when it can't.
    private static func testHistorySaveAsExample() {
        let directory = scratchDirectory("history-example")
        let file = directory.appendingPathComponent("terminal.json")
        try! JSONSerialization.data(withJSONObject: ["name": "Terminal", "prompt": "p"]).write(to: file)
        func record(mode: String?, final: String = "ls -la") -> DictationRecord {
            DictationRecord(
                timestamp: Date(), bundleID: "com.apple.Terminal", appName: "Terminal",
                raw: "ls dash la", final: final, mode: mode, durationMs: 900, cleanupMs: nil)
        }
        expect(HistoryExample.save(record(mode: nil), in: directory) == nil
                   && HistoryExample.save(record(mode: "Terminal", final: ""), in: directory) == nil,
               "an entry with no mode or no text offers no example")
        expect(HistoryExample.exampleMode(record(mode: "Terminal")) == "Terminal"
                   && HistoryExample.exampleMode(record(mode: nil)) == nil,
               "the menu item names the mode the dictation used")
        expect(HistoryExample.save(record(mode: "Terminal"), in: directory) == .saved(mode: "Terminal"),
               "Save as example appends to the entry's mode")
        let examples = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["examples"]
            as? [[String: Any]]
        expect(examples?.count == 1 && examples?.first?["input"] as? String == "ls dash la"
                   && examples?.first?["output"] as? String == "ls -la",
               "the example is the raw transcript in and the final text out (got \(String(describing: examples)))")
        for (mode, reason) in [("Terminal", "already has this example"), ("Gone", "isn't a mode anymore")] {
            let result = HistoryExample.save(record(mode: mode), in: directory)
            if case .failed(let text)? = result {
                expect(text.contains(reason), "saving to \(mode) fails inline: \(reason) (got \(text))")
            } else {
                expect(false, "saving to \(mode) fails inline: \(reason) (got \(String(describing: result)))")
            }
        }
        expect(HistoryExample.saved(mode: "Terminal").message == "Saved as an example for Terminal.",
               "the inline confirmation names the mode")
    }
}
#endif
