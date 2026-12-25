// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import ApplicationServices
import Foundation

/// Switches, rows, menus and searches in large windows: what a snapshot
/// offers, and what a background window lets an action do with it.
extension Selftest {
    static func testSemanticActions() {
        testSemanticCapturePolicy()
        testMenuPolicy()
        testMenuBarCache()
        testSnapshotAttachments()
        testSemanticBackgroundHost()
    }

    // MARK: - Fixtures

    private static let semanticMenuBar = ActionMenuBar(
        complete: true,
        top: ["Finder", "File", "View", "Go"],
        items: [
            ["Finder", "Settings…"], ["File", "New Folder"], ["View", "Show Sidebar"],
            ["View", "Show Path Bar"], ["Go", "Downloads"],
        ])

    /// Element 0 is the window; every other index is its direct child.
    private static func semanticElement(
        _ index: Int, _ role: String, _ label: String, _ actions: [String] = [], frame: CGRect? = nil,
        focused: Bool = false, toggle: ActionToggleState? = nil, expanded: Bool? = nil,
        settable: [ActionUISetState] = []
    ) -> ActionUIElement {
        ActionUIElement(index: index, parentIndex: index == 0 ? nil : 0, depth: index == 0 ? 0 : 1, role: role,
                        label: label, frame: frame, actions: actions, focused: focused, toggle: toggle,
                        expanded: expanded, settable: settable)
    }

    /// A switch in `state` that offers the opposite state through AXPress.
    private static func semanticSwitch(_ index: Int, _ label: String, _ state: ActionToggleState)
        -> ActionUIElement {
        let targets = ActionUISetPolicy.toggleTargets(state, hasPress: true)
        return semanticElement(index, "AXCheckBox", label, [ActionUICapability.axPress], toggle: state,
                               settable: ActionUISetState.ordered(targets))
    }

    private static func semanticSnapshot(
        id: String = "sem-1", complete: Bool = true,
        scope: ActionUIScope? = nil, wifi: ActionToggleState = .off,
        notifications: ActionToggleState = .off,
        menuBar: ActionMenuBar? = semanticMenuBar
    ) -> ActionUISnapshot {
        ActionUISnapshot(
            id: id, appName: "Finder", bundleID: "com.apple.finder",
            windowTitle: "Downloads", windowID: 9, complete: complete,
            elements: [
                semanticElement(0, "AXWindow", "Downloads"), semanticSwitch(1, "Wi-Fi", wifi),
                semanticElement(2, "AXRow", "Downloads", expanded: false, settable: [.selected, .expanded]),
                semanticSwitch(3, "Enable notifications", notifications),
                semanticElement(4, "AXRow", "Enable sync", settable: [.selected]),
                semanticElement(5, "AXCheckBox", "Send read receipts", [ActionUICapability.axPress],
                                toggle: .off, settable: [.on]),
            ],
            scope: scope, menuBar: menuBar)
    }

    // MARK: - Capture policy

    private static func testSemanticCapturePolicy() {
        // An unnamed control borrows the first text of the run before it.
        let text = { (value: String?) in (role: "AXStaticText", value: value) }
        let rows: [(String, [(role: String, value: String?)], String?)] = [
            ("a form row's title names it past a prose subtitle",
             [text("Set up Wi-Fi to wirelessly connect your Mac to the internet."), text("Wi-Fi")], "Wi-Fi"),
            ("two short texts (heading above a title?) name nothing",
             [text("Ask to join networks"), text("Wi-Fi")], nil),
            ("the text right before a control names it", [text("Wi-Fi")], "Wi-Fi"),
            ("no text before a control names nothing", [], nil),
            ("another control ends the run",
             [(role: "AXPopUpButton", value: nil), text("Ask to join networks")], nil),
            ("another control ends the run: no neighbouring row's text",
             [text("Hotspots"), (role: "AXCheckBox", value: nil), text("Wi-Fi")], "Hotspots"),
            ("prose is not a name", [text(String(repeating: "long prose ", count: 12))], nil),
        ]
        for (label, preceding, name) in rows {
            expectEqual(ActionDerivedLabelPolicy.rowTextLabel(preceding: preceding), name, label)
        }

        expectTable("only numeric 0/1/2 are toggle states", [
            (0, ActionToggleState.off), (1, .on), (2, .mixed), (3, nil), (0.5, nil),
        ]) { ActionToggleState(axValue: $0) }
        expectTable("a switch offers the opposite state, and only with AXPress", [
            ((ActionToggleState.on, true), [ActionUISetState.off]), ((.off, true), [.on]),
            ((.mixed, true), [.on, .off]), ((.off, false), []), ((nil, true), []),
        ]) { (state: ActionToggleState?, press: Bool) in
            ActionUISetPolicy.toggleTargets(state, hasPress: press)
        }
        expectTable("selected is offered only for an unselected, selectable AXRow", [
            (("AXRow", false, false, true), [ActionUISetState.selected]), (("AXRow", true, true, true), []),
            (("AXButton", false, true, true), []), (("AXRow", false, false, false), []),
        ]) { (row: (String, Bool, Bool, Bool)) in
            ActionUISetPolicy.selectionTargets(
                role: row.0, selected: row.1, ownSelectable: row.2, containerSelectable: row.3)
        }
        expectTable("disclosure offers only the opposite, settable state", [
            ((false, true), [ActionUISetState.expanded]), ((true, true), [.collapsed]), ((true, false), []),
        ]) { (row: (Bool, Bool)) in ActionUISetPolicy.disclosureTargets(expanded: row.0, changeable: row.1) }
        expect(ActionUISetState.ordered([.expanded, .selected, .on]) == [.on, .selected, .expanded],
               "set lists use one stable wire order")
        expectTable("derived row labels use the passive short-name rule", [
            ("Downloads", true), ("one two three four five six seven eight", true),
            ("one two three four five six seven eight nine", false), (String(repeating: "x", count: 81), false),
            ("   ", false),
        ]) { ActionDerivedLabelPolicy.isShortName($0) }
        expectTable("find queries are cleaned to 3-60 characters", [
            ("  Down   loads ", "Down loads"), ("ab", nil), (String(repeating: "a", count: 61), nil),
        ]) { ActionFindPolicy.cleanedQuery($0) }
        expectTable("find matching is normalized containment", [
            (("My Downloads", AppMatcher.normalize("downloads")), true), (("Desktop", "downloads"), false),
            (("anything", ""), false), ((nil, "downloads"), false),
        ]) { (row: (String?, String)) in ActionFindPolicy.matches(row.0, query: row.1) }
    }

    // MARK: - Menu policy

    private static func testMenuPolicy() {
        expectTable("only exactly ⌘, counts as the app menu's Settings item", [
            ((",", 0), true), ((",", nil), true), ((",", 1), false), (("q", 0), false),
        ]) { (key: (String, Int?)) in ActionMenuPolicy.isSettingsShortcut(cmdChar: key.0, modifiers: key.1) }
        // What a menu command does is the gate's business; the capture only
        // tidies titles.
        expectTable("captured titles are cleaned and bounded", [
            ("  New   Folder ", "New Folder"), ("", nil), ("—", nil),
            (String(repeating: "x", count: 81), nil), ("Quit Finder", "Quit Finder"), (nil, nil),
        ]) { ActionMenuPolicy.capturedComponent($0) }

        let bar = semanticMenuBar
        expectTable("menu paths match component-wise normalized, leaf only", [
            (["view", "SHOW  sidebar"], ["View", "Show Sidebar"]),
            (["Finder", "Settings"], ["Finder", "Settings…"]), (["View"], nil), (["View", "…"], nil),
        ]) { bar.entry(matching: $0) }
        let duplicated = ActionMenuBar(
            complete: true, top: ["View"], items: [["View", "Sidebar"], ["View", "sidebar"]])
        expect(duplicated.entry(matching: ["View", "Sidebar"]) == nil,
               "a path naming two entries resolves to none")
        let near = bar.deepestPrefix(of: ["View", "Hide Toolbar"])
        expect(near.prefix == ["View"] && near.children == ["Show Sidebar", "Show Path Bar"],
               "the repair note lists the deepest prefix's children")
        let overlong = bar.deepestPrefix(of: ["View", "Show Sidebar", "More"])
        expect(overlong.prefix == ["View"] && overlong.children == ["Show Sidebar", "Show Path Bar"],
               "a path past a leaf lists the leaf's siblings, like the engine")
        let top = bar.deepestPrefix(of: ["Window", "Zoom"])
        expect(top.prefix.isEmpty && top.children == ["Finder", "File", "View", "Go"],
               "a missing top-level menu lists the top components")
    }

    // MARK: - Cache

    private static func testMenuBarCache() {
        final class Clock { var now: TimeInterval = 1_000 }
        let clock = Clock()
        let lock = NSLock()
        var walks: [(Int, String)] = []
        let queue = DispatchQueue(label: "velora.selftest.menu-cache")
        let bar = ActionMenuBar(complete: true, top: ["View"], items: [["View", "Show Sidebar"]])
        let cache = ActionMenuBarCache(
            walk: { pid, bundleID in
                lock.lock()
                walks.append((pid, bundleID))
                lock.unlock()
                return bar
            },
            now: { clock.now }, queue: queue)

        cache.prewarm(pid: 42, bundleID: "com.apple.finder")
        queue.sync {}
        expect(walks.count == 1, "prewarm walks once off-main")
        cache.prewarm(pid: 42, bundleID: "com.apple.finder")
        queue.sync {}
        expect(walks.count == 1, "a fresh entry is not walked again")
        expect(cache.menuBar(pid: 42, bundleID: "com.apple.finder") == bar && walks.count == 1,
               "the first observation reads the prewarmed bar")
        expect(cache.menuBar(pid: 42, bundleID: "com.other.app") == nil || walks.count == 2,
               "a different bundle at the same pid is never served the old bar")
        queue.sync {}

        var background: ActionMenuBar?
        let done = DispatchSemaphore(value: 0)
        clock.now += ActionMenuBarCache.ttl + 1
        let before = walks.count
        DispatchQueue.global().async {
            background = cache.menuBar(pid: 42, bundleID: "com.apple.finder")
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        expect(background == bar && walks.count == before + 1,
               "an expired entry is walked again off the main thread")

        cache.invalidate(pid: 42)
        expect(cache.menuBar(pid: 42, bundleID: "com.apple.finder") == nil,
               "the main thread never walks; an invalidated pid misses")
        queue.sync {}
        expect(walks.count == before + 2 && cache.menuBar(pid: 42, bundleID: "com.apple.finder") == bar,
               "a main-thread miss prewarms for the next turn")
        expect(cache.menuBar(pid: 0, bundleID: "com.apple.finder") == nil
               && cache.menuBar(pid: 42, bundleID: "") == nil, "invalid keys never walk")
    }

    // MARK: - Attachments

    private static func testSnapshotAttachments() {
        let retained = ScreenActionUISnapshot(
            observation: semanticSnapshot(menuBar: nil), applicationElement: AXUIElementCreateSystemWide(),
            focusedWindow: AXUIElementCreateSystemWide(), elementsByIndex: [:], writeBaselines: [1: "x"])
        let attached = retained.replacingObservation(retained.observation.withMenuBar(semanticMenuBar))
        expect(attached.observation.menuBar == semanticMenuBar && attached.observation.id == "sem-1"
               && attached.writeBaselines == [1: "x"], "attaching the menu bar keeps the retained capabilities")
        let stripped = semanticSnapshot().elements[1].replacing(actions: [])
        expect(stripped.toggle == .off && stripped.settable == [.on] && stripped.actions.isEmpty,
               "stripping capabilities keeps semantic state")
    }

    // MARK: - Background host

    private static func testSemanticBackgroundHost() {
        let system = FakeActionHost()
        system.frontmost = ("Ghostty", "com.mitchellh.ghostty")
        system.foregroundWindowValue = ActionWindowIdentity(
            name: "Ghostty", bundleID: "com.mitchellh.ghostty", pid: 700, windowID: 70)
        let transport = FakeCuaTransport()
        scriptNotesWorld(transport)
        let dummy = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)

        var complete = true
        var wifi = ActionToggleState.off
        var generation = 0
        var sets: [(index: Int, state: ActionUISetState)] = []
        var setResult = ActionUISetResult.verified
        var menuPresses: [[String]] = []
        var menuResult = ScreenContext.MenuPressResult.pressed
        var invalidated: [Int] = []
        var finds: [String] = []
        var presses: [Int] = []

        func native(scope: ActionUIScope? = nil) -> ScreenActionUISnapshot {
            generation += 1
            let elements = [
                semanticElement(0, "AXWindow", "My Note", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                semanticSwitch(1, "Wi-Fi", wifi),
                semanticElement(2, "AXButton", scope != nil ? "Downloads Folder" : "About",
                                [ActionUICapability.axPress]),
                semanticElement(3, "AXTextArea", "Body", [ActionUICapability.axFocus]),
            ]
            let observation = ActionUISnapshot(
                id: "bg-\(generation)", source: .native, appName: "Notes", bundleID: "com.apple.Notes",
                windowTitle: "My Note", windowID: 9, complete: scope != nil || complete, elements: elements,
                scope: scope)
            return ScreenActionUISnapshot(
                observation: observation, applicationElement: dummy, focusedWindow: dummy,
                elementsByIndex: [0: dummy, 1: dummy, 2: dummy, 3: dummy], writeBaselines: [3: ""])
        }

        let host = makeRoutedHost(
            system: system, transport: transport,
            nativeSnapshot: { pid, windowID, _, _ in pid == 500 && windowID == 9 ? native() : nil },
            nativePress: { index, _, _ in
                presses.append(index)
                return true
            },
            nativeFind: { full, query in
                finds.append(query)
                guard full.observation.windowID == 9 else { return nil }
                return native(scope: ActionUIScope(query: query, matches: 1))
            },
            nativeSet: { index, state, _ in
                sets.append((index, state))
                if setResult == .verified { wifi = state == .on ? .on : .off }
                return setResult
            },
            nativeMenuPress: { path, _ in
                menuPresses.append(path)
                return menuResult
            },
            menuBar: { pid, bundleID in
                pid == 500 && bundleID == "com.apple.Notes"
                    ? ActionMenuBar(complete: true, top: ["View", "Format"],
                                    items: [["View", "Show Folders"], ["Format", "Checklist"]])
                    : nil
            },
            invalidateMenuBar: { invalidated.append($0) })
        func setWifi(_ snapshot: ActionUISnapshot, _ state: ActionUISetState) -> ActionUISetResult {
            host.setElement(snapshot.elements[1], snapshotID: snapshot.id, state: state)
        }

        host.beginActionInputSession(command: "turn on wi-fi in Notes")
        _ = host.openApp(named: "Notes")
        _ = host.frontmostApp()
        guard let first = host.uiSnapshot()
        else { expect(false, "the semantic native background tree is available"); return }
        expect(first.menuBar?.items.count == 2 && first.elements[1].toggle == .off
               && first.elements[1].settable == [.on] && first.elements[3].actions.isEmpty,
               "background observations keep semantic state and the menu bar")
        expect(setWifi(first, .off) == .stale && sets.isEmpty,
               "a state the element does not offer is refused before acting")
        expect(setWifi(first, .on) == .verified && sets.count == 1 && sets[0].index == 1
               && sets[0].state == .on,
               "background set_ui acts on the exact routed element")
        expect(setWifi(first, .on) == .stale && sets.count == 1, "a set invalidates the snapshot it used")
        guard let toggled = host.uiSnapshot() else { expect(false, "the toggled tree is re-observed"); return }
        expect(toggled.elements[1].toggle == .on, "the next look shows the switch on")

        expect(host.pressMenuItem(path: ["View", "Hide Folders"], snapshotID: toggled.id) == .stale
               && menuPresses.isEmpty, "an unlisted menu path never reaches the target")
        expect(host.pressMenuItem(path: ["view", "show folders"], snapshotID: toggled.id) == .pressed
               && menuPresses == [["View", "Show Folders"]] && invalidated == [500],
               "a background menu command uses the captured path and invalidates the cache")
        guard let afterMenu = host.uiSnapshot()
        else { expect(false, "the tree is re-observed after a menu command"); return }
        menuResult = .refused
        expect(host.pressMenuItem(path: ["Format", "Checklist"], snapshotID: afterMenu.id) == .stale
               && host.actionFailureReason == nil, "a live refusal is recoverable")

        // Busy window: partial native tree, then sticky find scope.
        complete = false
        guard let partial = host.uiSnapshot()
        else { expect(false, "a partial native tree is observed, not dropped"); return }
        expect(partial.source == .native && !partial.complete && partial.scope == nil && partial.menuBar != nil,
               "a busy window is returned partial with its menu bar")
        expect(host.pressElement(partial.elements[2], snapshotID: partial.id) == .pressed && presses == [2],
               "a control that is listed can be pressed, whatever else the window holds")
        guard host.uiSnapshot() != nil else { expect(false, "the busy window is observed again"); return }
        expect(!host.findUI(text: "x"), "a too-short query stores nothing")
        expect(host.findUI(text: "Downloads"), "find stores a query for the routed native window")
        guard let scoped = host.uiSnapshot() else { expect(false, "the find-scoped tree is observed"); return }
        expect(scoped.isFindScoped && scoped.complete && scoped.scope?.query == "Downloads"
               && finds == ["Downloads"] && scoped.menuBar != nil,
               "a partial walk is replaced by the find-scoped walk")
        expect(host.pressElement(scoped.elements[2], snapshotID: scoped.id) == .pressed && presses == [2, 2],
               "what the search found can be pressed")
        guard let scopedAgain = host.uiSnapshot() else { expect(false, "the find scope is sticky"); return }
        expect(scopedAgain.isFindScoped && finds.count == 2,
               "the find scope stays for later partial observations")
        expect(setWifi(scopedAgain, .off) == .verified, "a complete find-scoped tree authorizes set_ui")

        complete = true
        guard let full = host.uiSnapshot() else { expect(false, "a complete walk is observed"); return }
        expect(!full.isFindScoped && full.complete && finds.count == 2,
               "a complete full-window walk is returned as-is")

        complete = false
        setResult = .unverified
        guard let partialAgain = host.uiSnapshot()
        else { expect(false, "the busy window is observed again"); return }
        expect(partialAgain.isFindScoped, "the query survives a complete observation of the same window")
        expect(setWifi(partialAgain, .on) == .unverified
               && host.actionFailureReason?.contains("could not be verified") == true,
               "an unverified background set ends the action")

        host.beginActionInputSession(command: "next")
        expect(!host.findUI(text: "Downloads") || host.actionFailureReason == nil,
               "a new session drops the route and its find query")
        host.endActionInputSession()
    }
}

#endif
