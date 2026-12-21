// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import ApplicationServices
import Foundation

/// set_ui, menu_item, and find_ui: the pure policies, the plan contract the
/// engine mirrors, the executor outcomes, and both hosts' authority rules.
extension Selftest {
    static func testSemanticActions() {
        testSemanticCapturePolicy()
        testMenuPolicy()
        testMenuBarCache()
        testSemanticPayload()
        testSetUIDecoding()
        testMenuItemDecoding()
        testFindUIDecoding()
        testSemanticExecutor()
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

    /// An empty Cua tree of the same Finder window.
    private static func semanticCuaSnapshot(complete: Bool, menuBar: ActionMenuBar? = nil) -> ActionUISnapshot {
        ActionUISnapshot(
            id: "cua-1", source: .cua, appName: "Finder", bundleID: "com.apple.finder",
            windowTitle: "Downloads", windowID: 9, complete: complete, elements: [], menuBar: menuBar)
    }

    private static func semanticState(
        _ snapshot: ActionUISnapshot = semanticSnapshot(),
        command: String = "turn on wi-fi in Finder"
    ) -> ActionPlan.BatchState {
        var state = ActionPlan.BatchState()
        state.structuredUIAvailable = true
        state.structuredUIComplete = snapshot.complete
        state.structuredUISnapshot = snapshot
        state.spokenCommand = command
        return state
    }

    private static func decodeSemantic(
        _ steps: String, _ snapshot: ActionUISnapshot = semanticSnapshot(),
        command: String = "turn on wi-fi in Finder"
    ) -> Result<ActionPlan, ActionPlanError> {
        var state = semanticState(snapshot, command: command)
        let json = "{\"sends\":false,\"steps\":[\(steps)]}"
        if let plan = decodeBatch(json, state: &state) { return .success(plan) }
        state = semanticState(snapshot, command: command)
        return .failure(decodeBatchError(json, state: &state) ?? .notAnObject)
    }

    private static let finderCheckpoint =
        "{\"do\":\"wait_frontmost\",\"app\":\"Finder\"}"

    /// The Finder checkpoint, then a `set_ui` step on `snapshot`.
    private static func semanticSet(
        _ index: Int, _ role: String, _ label: String, _ state: String, snapshot: String = "sem-1"
    ) -> String {
        finderCheckpoint + ",{\"do\":\"set_ui\",\"snapshot\":\"\(snapshot)\",\"index\":\(index),"
            + "\"role\":\"\(role)\",\"label\":\"\(label)\",\"state\":\"\(state)\"}"
    }

    /// The Finder checkpoint, then a `menu_item` step whose `path` is the raw JSON `path`.
    private static func semanticMenu(_ path: String) -> String {
        finderCheckpoint + ",{\"do\":\"menu_item\",\"path\":\(path)}"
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

        // The app's copy of the engine's toggle command reading.
        expectTable("toggle target mirrors the engine", [
            ("turn on wifi", "wifi"), ("turn on the Wi-Fi", "wifi"),
            ("enable Wi-Fi", "wifi"), ("turn wi fi off", "wifi"),
            ("turn the wifi on please", "wifi"),
            ("please switch wifi on", "wifi"),
            ("turn on wifi calling", "wificalling"),
            ("turn on Find My", "findmy"),
            ("turn on Switch Control", "switchcontrol"),
            ("turn on Wi-Fi and turn on Bluetooth", "wifiandturnonbluetooth"),
            ("can you turn on wifi", ""), ("turn it", ""),
        ]) { ActionToggleCommand.target($0) }
        expectTable("only one explicit on/off state is a requested state", [
            ("turn on wifi", ActionToggleState.on), ("disable wifi", .off), ("turn on wifi off", nil),
            ("toggle wifi", nil),
        ]) { ActionToggleCommand.requestedState($0) }
        let wifiOn = ActionObservedToggle(snapshotID: "s", index: 1, label: "Wi‑Fi", state: .on)
        for command in ["turn on wifi", "please switch the Wi-Fi on"] {
            expect(wifiOn.answers(command),
                   "an observed switch answers the command that names it whole: \(command)")
        }
        for command in ["turn off wifi", "turn on wifi calling", "turn on Wi-Fi 以外", "open wifi"] {
            expect(!wifiOn.answers(command),
                   "another state, a longer target, or no toggle is not answered: \(command)")
        }
        let find = ActionObservedToggle(snapshotID: "s", index: 1, label: "Find", state: .on)
        expect(!find.answers("turn on Find My"),
               "a switch named by part of the command's target is not answered")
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
        let noCommand = ActionMenuPolicy.noCommandModifierBit
        let shortcuts: [(String, (String?, Int?, Int?, Int?), Bool)] = [
            ("⌘Q is denied", ("Q", nil, nil, 0), true),
            ("the Q key code is denied", (nil, 12, nil, 0), true),
            ("reversible ⌘W is allowed", ("w", nil, nil, 0), false),
            ("reversible ⌘S is allowed", ("S", nil, nil, 0), false),
            ("⌘⇧N stays allowed", ("N", 45, nil, 1), false),
            ("a shortcut without ⌘ stays allowed", ("Q", 12, nil, noCommand | 2), false),
            ("no shortcut stays allowed", (nil, nil, nil, 0), false),
            ("an empty shortcut stays allowed", ("", nil, 0, nil), false),
        ]
        for (label, key, denied) in shortcuts {
            expectEqual(ActionMenuPolicy.shortcutIsDenied(
                cmdChar: key.0, virtualKey: key.1, glyph: key.2, modifiers: key.3), denied, label)
        }
        expectTable("only exactly ⌘, counts as the app menu's Settings item", [
            ((",", 0), true), ((",", nil), true), ((",", 1), false), (("q", 0), false),
        ]) { (key: (String, Int?)) in ActionMenuPolicy.isSettingsShortcut(cmdChar: key.0, modifiers: key.1) }
        // Ordinary navigation commands pass: no substring false positive.
        expectTable("destructive/commit menu components are refused; ordinary edits pass", [
            ("Move to Trash", true), ("Quit Finder", true), ("Send Message", true), ("Paste", false),
            ("Undo Typing", false), ("Close Window", false), ("Show Sidebar", false), ("New Folder", false),
            ("Downloads", false), ("Settings…", false), ("Picture", false),
        ]) { ActionMenuPolicy.componentIsDenied($0) }
        let limits = ActionPlan.Limits.self
        expect(limits.menuDenyWords.isEmpty && limits.toggleExemptWords == ["quit", "reset"],
               "the two mirrored word lists hold the spec's words")
        expectTable("captured titles are cleaned, bounded, and policy-checked", [
            ("  New   Folder ", "New Folder"), ("", nil), ("—", nil),
            (String(repeating: "x", count: 81), nil), ("Quit Finder", nil), ("Paste", "Paste"), (nil, nil),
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
        let paths: [(Any, [String]?)] = [
            ("View > Show  Sidebar", ["View", "Show Sidebar"]), ("Go › Downloads", ["Go", "Downloads"]),
            ("File→New Folder", ["File", "New Folder"]), (["View", "Show Sidebar"], ["View", "Show Sidebar"]),
            (["View", 3] as [Any], nil), (7, nil),
        ]
        for (raw, components) in paths {
            expectEqual(ActionPlan.menuPathComponents(raw), components,
                        "a path is a list or one string split on > › →")
        }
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

    // MARK: - Payload

    private static func testSemanticPayload() {
        let payload = semanticSnapshot(scope: ActionUIScope(query: "Downloads", matches: 2)).payload
        let elements = payload["elements"] as? [[String: Any]] ?? []
        expect(elements.count == 6 && elements[1]["toggle"] as? String == "off"
               && elements[1]["set"] as? [String] == ["on"] && elements[2]["expanded"] as? Bool == false
               && elements[2]["set"] as? [String] == ["selected", "expanded"]
               && elements[0]["toggle"] == nil && elements[0]["set"] == nil && elements[0]["expanded"] == nil,
               "toggle/expanded/set are emitted only where present")
        let scope = payload["scope"] as? [String: Any]
        expect(scope?["kind"] as? String == "find" && scope?["query"] as? String == "Downloads"
               && scope?["matches"] as? Int == 2, "a find-scoped snapshot carries its scope")
        let menu = payload["menu_bar"] as? [String: Any]
        let items = menu?["items"] as? [[String: Any]]
        expect(menu?["complete"] as? Bool == true
               && menu?["top"] as? [String] == ["Finder", "File", "View", "Go"]
               && items?.first?["path"] as? [String] == ["Finder", "Settings…"],
               "the menu bar serializes as complete/top/items[path]")
        let plain = semanticSnapshot(menuBar: nil).payload
        expect(plain["scope"] == nil && plain["menu_bar"] == nil,
               "scope and menu_bar are absent unless observed")
        expect(JSONSerialization.isValidJSONObject(payload), "the semantic payload is valid JSON")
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

    // MARK: - set_ui

    private static func testSetUIDecoding() {
        let wifiOn = semanticSet(1, "AXCheckBox", "Wi-Fi", "on")
        if case .success(let plan) = decodeSemantic(wifiOn) {
            expect(plan.steps.last == .setUI(
                    snapshotID: "sem-1", index: 1, role: "AXCheckBox", label: "Wi-Fi", state: .on),
                   "set_ui on an offered target state decodes")
        } else { expect(false, "set_ui on an offered target state decodes") }
        let wifiSet = "{\"do\":\"set_ui\",\"snapshot\":\"sem-1\",\"index\":1,\"role\":\"AXCheckBox\","
            + "\"label\":\"Wi-Fi\",\"state\":\"on\"}"
        let refusals: [(String, String, ActionPlanError)] = [
            ("a state the element does not list is refused", semanticSet(1, "AXCheckBox", "Wi-Fi", "off"),
             .invalidStructuredUICapability(step: 1)),
            ("set_ui needs a focus checkpoint", wifiSet, .inputBeforeFocus(step: 0)),
            ("set_ui ends its batch", wifiOn + "," + finderCheckpoint, .pressRequiresFreshObservation(step: 1)),
            ("role identity is exact", semanticSet(1, "AXButton", "Wi-Fi", "on"),
             .invalidStructuredUICapability(step: 1)),
            ("snapshot identity is exact", semanticSet(1, "AXCheckBox", "Wi-Fi", "on", snapshot: "sem-0"),
             .invalidStructuredUICapability(step: 1)),
            // Toggle exemptions name settings; a non-exempt committing word still refuses on/off.
            ("a non-exempt committing word still refuses on/off",
             semanticSet(5, "AXCheckBox", "Send read receipts", "on"),
             .committingPressLabel("Send read receipts")),
        ]
        for (label, steps, error) in refusals { expectEqual(decodeSemantic(steps), .failure(error), label) }
        for bad in ["ON", "toggle", "mixed", ""] {
            expectEqual(decodeSemantic(semanticSet(1, "AXCheckBox", "Wi-Fi", bad)),
                        .failure(.missingField(step: 1, field: "state")),
                        "state '\(bad)' is not a wire enum value")
        }
        expect(decodeSemantic(semanticSet(3, "AXCheckBox", "Enable notifications", "on"),
                              command: "enable notifications").isSuccess,
               "on/off may name enable/disable settings")
        expect(decodeSemantic(semanticSet(4, "AXRow", "Enable sync", "selected")).isSuccess,
               "selecting a row is navigation: no press denylist")
        expectTable("the toggle exemption applies to on/off; other commits still refuse", [
            (("Enable notifications", ActionUISetState.on), false), (("Turn off Bluetooth", .off), false),
            (("Reset on exit", .on), false), (("Delete account", .on), true),
        ]) { (row: (String, ActionUISetState)) in ActionPlan.setLabelIsCommitting(row.0, state: row.1) }
        expect(ActionPlan.pressLabelIsCommitting("Reset settings"), "a press on a reset label still commits")
        expectTable("selection and disclosure are navigation: no denylist", [
            (("Trash", ActionUISetState.selected), false), (("Lock Screen", .selected), false),
            (("Wallet & Apple Pay", .selected), false), (("Archive", .expanded), false),
        ]) { (row: (String, ActionUISetState)) in ActionPlan.setLabelIsCommitting(row.0, state: row.1) }

        expectEqual(decodeSemantic(wifiOn, semanticSnapshot(complete: false)),
                    .failure(.incompleteStructuredUI(step: 1)), "a partial tree authorizes no set_ui")
        expect(decodeSemantic(semanticSet(2, "AXRow", "Downloads", "selected"),
                              semanticSnapshot(scope: ActionUIScope(query: "Downloads", matches: 1)),
                              command: "open downloads").isSuccess,
               "a complete find-scoped tree authorizes navigation set_ui")

        // Carried state equals press_ui's.
        var seed = semanticState()
        seed.pendingText = true
        seed.pendingValue = "hello"
        seed.pendingIndex = 7
        seed.pendingRole = "AXTextArea"
        seed.pendingLabel = "body"
        func stateAfter(_ step: ActionStep) -> ActionPlan.BatchState {
            ActionPlan.state(after: ActionPlan(goal: "", sends: false, steps: [step], unsupported: nil),
                             executedCount: 1, seed: seed)
        }
        let after = stateAfter(
            .setUI(snapshotID: "sem-1", index: 1, role: "AXCheckBox", label: "Wi-Fi", state: .on))
        let pressAfter = stateAfter(.pressUI(snapshotID: "sem-1", index: 1, role: "AXCheckBox", label: "Wi-Fi"))
        expect(after.unverifiedText && after.pendingValue.isEmpty && after.pendingIndex == nil
               && after.pendingText && after == pressAfter, "set_ui carries exactly press_ui's state effect")
        expect(stateAfter(.menuItem(snapshotID: "sem-1", path: ["View", "Show Sidebar"])) == pressAfter,
               "menu_item carries exactly press_ui's state effect")
        let findAfter = stateAfter(.findUI("Downloads"))
        expect(findAfter.pendingValue == "hello" && findAfter.pendingIndex == 7 && !findAfter.unverifiedText,
               "find_ui changes no text or focus state")

        // verify_state on/off. ("Wi-Fi" splits into two short words the shared command-mention rule ignores,
        // so the switch here is "Enable notifications".)
        func verify(_ index: Int, _ label: String, _ assertion: String) -> String {
            "{\"do\":\"verify_state\",\"snapshot\":\"sem-1\",\"index\":\(index),\"role\":\"AXCheckBox\","
                + "\"label\":\"\(label)\",\"assert\":\"\(assertion)\"}"
        }
        let onSnapshot = semanticSnapshot(notifications: .on)
        let verifyOn = verify(3, "Enable notifications", "on")
        expect(decodeSemantic(verifyOn, onSnapshot, command: "enable notifications").isSuccess,
               "verify_state on proves a switch the command names")
        let unprovable: [(String, String, ActionUISnapshot, String)] = [
            ("verify_state off needs the current state", verify(3, "Enable notifications", "off"), onSnapshot,
             "enable notifications"),
            ("verify_state on needs a label the command names", verifyOn, onSnapshot, "open downloads"),
            ("verify_state on needs the switch to be on", verifyOn, semanticSnapshot(), "enable notifications"),
        ]
        for (label, step, snapshot, command) in unprovable {
            expectEqual(decodeSemantic(step, snapshot, command: command),
                        .failure(.invalidStructuredUICapability(step: 0)), label)
        }
        expect(decodeSemantic(verifyOn, semanticSnapshot(
                scope: ActionUIScope(query: "notifications", matches: 1), notifications: .on),
                              command: "enable notifications").isSuccess,
               "verify_state stays allowed on a complete find-scoped tree")

        // A joined label: the whole of "Wi-Fi" equals "wifi" or "wi fi" in the command, though its words are
        // too short to share.
        let verifyWifi = verify(1, "Wi-Fi", "on")
        let wifiOnSnapshot = semanticSnapshot(wifi: .on)
        for command in ["turn on wi-fi", "turn on wifi", "turn wi fi on", "turn on wifi calling"] {
            expect(decodeSemantic(verifyWifi, wifiOnSnapshot, command: command).isSuccess,
                   "verify_state on names Wi-Fi from '\(command)'")
        }
        expectEqual(decodeSemantic(verifyWifi, wifiOnSnapshot, command: "turn on bluetooth"),
                    .failure(.invalidStructuredUICapability(step: 0)),
                    "a joined label still needs the whole label in the command")

        // A plain press on a switch is refused even with AXPress: "turn on" an on switch would turn it off.
        let pressWifi = #"{"do":"press_ui","snapshot":"sem-1","index":1,"role":"AXCheckBox","label":"Wi-Fi"}"#
        expectEqual(decodeSemantic(finderCheckpoint + "," + pressWifi),
                    .failure(.invalidStructuredUICapability(step: 1)),
                    "press_ui on a switch is refused; set_ui sets it")
    }

    // MARK: - menu_item

    private static func testMenuItemDecoding() {
        let sidebar = semanticMenu(#"["View","Show Sidebar"]"#)
        for (label, path) in [
            ("menu_item binds the current snapshot's exact entry", #"["View","Show Sidebar"]"#),
            ("a string path is split and normalized to the captured titles", #""view > show sidebar""#),
        ] {
            if case .success(let plan) = decodeSemantic(semanticMenu(path), command: "show the sidebar") {
                expect(plan.steps.last == .menuItem(snapshotID: "sem-1", path: ["View", "Show Sidebar"]), label)
            } else { expect(false, "\(label): the menu path decodes") }
        }
        expectEqual(decodeSemantic(semanticMenu(#"["File","Move to Trash"]"#)),
                    .failure(.committingMenuItem("Move to Trash")),
                    "destructive press-denylist menu components are refused first")
        if case .failure(let error) = decodeSemantic(semanticMenu(#"["View","Hide Toolbar"]"#)),
           case .menuItemNotFound(let path, let prefix, let children) = error {
            expect(path == ["View", "Hide Toolbar"] && prefix == ["View"]
                   && children == ["Show Sidebar", "Show Path Bar"]
                   && error.message.contains("under \"View\" the menu has:")
                   && error.message.contains("\"Show Path Bar\"") && error.message.count <= 400,
                   "a missing path names the deepest prefix and its children")
        } else { expect(false, "a missing menu path is a repairable PlanError") }
        if case .failure(let error) = decodeSemantic(semanticMenu(#"["Window","Zoom"]"#)),
           case .menuItemNotFound(_, let prefix, let children) = error {
            expect(prefix.isEmpty && children == ["Finder", "File", "View", "Go"]
                   && error.message.contains("the menu bar has:"), "a missing top menu lists the menu bar")
        } else { expect(false, "a missing top menu is a repairable PlanError") }
        let tooLong = String(repeating: "x", count: 81)
        for bad in [
            "[]", "[\"A\",\"B\",\"C\",\"D\",\"E\",\"F\"]", "[\"View\",\"\"]",
            "[\"View\",\"\(tooLong)\"]", "[\"View\",3]", "5",
        ] {
            expectEqual(decodeSemantic(semanticMenu(bad)), .failure(.invalidMenuPath(step: 1)),
                        "menu path \(bad.prefix(20)) is malformed")
        }
        let cua = semanticCuaSnapshot(complete: true, menuBar: semanticMenuBar)
        let refusals: [(String, String, ActionUISnapshot, ActionPlanError)] = [
            ("menu_item needs a focus checkpoint", #"{"do":"menu_item","path":["View","Show Sidebar"]}"#,
             semanticSnapshot(), .inputBeforeFocus(step: 0)),
            ("menu_item ends its batch", sidebar + "," + finderCheckpoint, semanticSnapshot(),
             .pressRequiresFreshObservation(step: 1)),
            ("a checkpoint on another app cannot use this app's menu bar",
             #"{"do":"wait_frontmost","app":"Safari"},{"do":"menu_item","path":["View","Show Sidebar"]}"#,
             semanticSnapshot(), .invalidStructuredUICapability(step: 1)),
            ("menu_item requires a native snapshot", sidebar, cua, .invalidStructuredUICapability(step: 1)),
        ]
        for (label, steps, snapshot, error) in refusals {
            expectEqual(decodeSemantic(steps, snapshot), .failure(error), label)
        }
        if case .failure(let error) = decodeSemantic(sidebar, semanticSnapshot(menuBar: nil)),
           case .menuItemNotFound = error {
            expect(error.message.contains("lists no enabled items"),
                   "no observed menu bar refuses with a repair note")
        } else { expect(false, "menu_item without an observed menu bar is refused") }
        let goDownloads = semanticMenu(#"["Go","Downloads"]"#)
        expect(decodeSemantic(goDownloads, semanticSnapshot(complete: false)).isSuccess,
               "menu_item does not depend on window-tree completeness")
    }

    // MARK: - find_ui

    private static func testFindUIDecoding() {
        if case .success(let plan) = decodeSemantic(#"{"do":"find_ui","text":"  Downloads "}"#,
                                                    semanticSnapshot(complete: false)) {
            expect(plan.steps == [.findUI("Downloads")],
                   "find_ui needs no checkpoint and works on a partial tree")
        } else { expect(false, "find_ui on a partial native tree decodes") }
        for bad in ["ab", "!!!!", String(repeating: "a", count: 61)] {
            expectEqual(decodeSemantic("{\"do\":\"find_ui\",\"text\":\"\(bad)\"}"),
                        .failure(.invalidFindQuery(step: 0)), "find text '\(bad.prefix(8))' is refused")
        }
        let find = #"{"do":"find_ui","text":"Downloads"}"#
        expectEqual(decodeSemantic(find + "," + finderCheckpoint),
                    .failure(.findRequiresFreshObservation(step: 0)), "find_ui ends its batch")
        expectEqual(decodeSemantic(find, semanticCuaSnapshot(complete: false)),
                    .failure(.invalidStructuredUICapability(step: 0)), "find_ui requires a native snapshot")

        // Find-scoped trees grant navigation only.
        let elements = [
            semanticElement(0, "AXWindow", "My Note"),
            semanticElement(1, "AXTextArea", "Body", [ActionUICapability.axFocus], focused: true),
            semanticElement(2, "AXButton", "Body Settings", [ActionUICapability.axPress]),
        ]
        func notes(_ scope: ActionUIScope?) -> ActionUISnapshot {
            ActionUISnapshot(id: "find-1", appName: "Notes", bundleID: "com.apple.Notes",
                             windowTitle: "My Note", windowID: 9, complete: true, elements: elements,
                             scope: scope)
        }
        let scoped = notes(ActionUIScope(query: "Body", matches: 2))
        let unscoped = notes(nil)
        let typeStep = """
            {"do":"wait_frontmost","app":"Notes"},{"do":"type_text","text":"hello","snapshot":"find-1",
             "index":1,"role":"AXTextArea","label":"Body"}
            """
        expect(decodeSemantic(typeStep, unscoped, command: "write hello in Body").isSuccess,
               "the same indexed text step passes on an unscoped tree")
        expect(!decodeSemantic(typeStep, scoped, command: "write hello in Body").isSuccess,
               "a find-scoped tree authorizes no indexed text")
        expect(decodeSemantic("""
            {"do":"wait_frontmost","app":"Notes"},{"do":"press_ui","snapshot":"find-1","index":2,
             "role":"AXButton","label":"Body Settings"}
            """, scoped, command: "open body settings").isSuccess,
               "a complete find-scoped tree authorizes press_ui")
        let verifyJSON = """
            {"sends":false,"steps":[{"do":"wait_frontmost","app":"Notes"},
              {"do":"verify_ui","snapshot":"find-1","index":1,"role":"AXTextArea","label":"Body",
               "target":"Body","purpose":"target","attestation":"engine"}]}
            """
        for (label, snapshot, passes) in [
            ("a find-scoped tree is never verify_ui evidence", scoped, false),
            ("the same verify_ui passes on an unscoped tree", unscoped, true),
        ] {
            var state = semanticState(snapshot, command: "write in Body")
            state.requireUITargetVerification = true
            expect((decodeBatch(verifyJSON, state: &state) != nil) == passes, label)
        }
        expect(ActionUIScope(query: "Body", matches: 2).isFind && scoped.isFindScoped && !unscoped.isFindScoped,
               "the find scope is recognized by kind")
    }

    // MARK: - Executor

    private static func testSemanticExecutor() {
        func host() -> FakeActionHost {
            let fake = FakeActionHost()
            fake.frontmost = ("Finder", "com.apple.finder")
            fake.uiSnapshotValue = semanticSnapshot()
            return fake
        }
        func run(_ host: FakeActionHost, _ steps: [ActionStep]) -> ActionRunResult {
            ActionExecutor(host: host).run(ActionPlan(goal: "", sends: false, steps: steps, unsupported: nil))
        }
        func failure(_ outcome: ActionOutcome) -> (reason: String, recoverable: Bool)? {
            if case .failed(_, let reason, let recoverable) = outcome { return (reason, recoverable) }
            return nil
        }
        let checkpoint = ActionStep.waitFrontmost(app: "Finder", timeoutMs: 1000)
        let setWifi: [ActionStep] = [
            checkpoint, .setUI(snapshotID: "sem-1", index: 1, role: "AXCheckBox", label: "Wi-Fi", state: .on),
        ]

        let verified = host()
        verified.setUIResult = .verified
        let verifiedRun = run(verified, setWifi)
        expect(verifiedRun.outcome == .completed && verified.setUICalls.count == 1
               && verified.setUICalls[0].index == 1 && verified.setUICalls[0].state == .on
               && verifiedRun.evidence.contains(.unverifiedEffect(.setUI))
               && verified.sleepCalls == [ActionExecutor.indexedPressSettleMs]
               && verified.interactionCalls == 1,
               "a verified set_ui is an effect that settles like a press")
        let stale = host()
        stale.setUIResult = .stale
        expect(failure(run(stale, setWifi).outcome)?.recoverable == true,
               "a stale set_ui asks for a fresh turn")
        let unverified = host()
        unverified.setUIResult = .unverified
        if let failed = failure(run(unverified, setWifi).outcome) {
            expect(!failed.recoverable && failed.reason.contains("could not be verified")
                   && failed.reason.contains("not retried"),
                   "an unverified set_ui ends the action without a retry")
        } else { expect(false, "an unverified set_ui fails") }

        let showSidebar = [checkpoint, ActionStep.menuItem(snapshotID: "sem-1", path: ["View", "Show Sidebar"])]
        let menuHost = host()
        menuHost.menuItemResult = true
        let menuRun = run(menuHost, showSidebar)
        expect(menuRun.outcome == .completed && menuHost.menuItemCalls == [["View", "Show Sidebar"]]
               && menuRun.evidence.contains(.unverifiedEffect(.menuItem)),
               "a menu command runs once by exact path")
        let refusedMenu = host()
        expect(failure(run(refusedMenu, showSidebar).outcome)?.recoverable == true
               && refusedMenu.menuItemCalls.isEmpty, "an unavailable menu command is a recoverable refusal")
        let terminalMenu = host()
        terminalMenu.failureReason = "The menu command was not accepted."
        let terminal = failure(run(terminalMenu, showSidebar).outcome)
        expect(terminal?.recoverable == false && terminal?.reason == "The menu command was not accepted.",
               "a host's terminal reason ends the action")

        let finder = host()
        finder.findUIResult = true
        let findRun = run(finder, [.findUI("Downloads")])
        expect(findRun.outcome == .completed && finder.findUICalls == ["Downloads"] && findRun.evidence.isEmpty
               && finder.interactionCalls == 0, "find_ui stores a query and is no effect")
        expect(failure(run(host(), [.findUI("Downloads")]).outcome)?.recoverable == true,
               "an unsearchable window is recoverable")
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
            nativeToggle: { index, _ in index == 1 ? wifi : nil },
            menuBar: { pid, bundleID in
                pid == 500 && bundleID == "com.apple.Notes"
                    ? ActionMenuBar(complete: true, top: ["View", "Format"],
                                    items: [["View", "Show Folders"], ["Format", "Checklist"]])
                    : nil
            },
            invalidateMenuBar: { invalidated.append($0) })
        func setWifi(_ snapshot: ActionUISnapshot, _ state: ActionUISetState) -> ActionUISetResult {
            host.setElement(index: 1, snapshotID: snapshot.id, label: "Wi-Fi", role: "AXCheckBox", state: state,
                            expecting: "com.apple.Notes")
        }
        func verifyWifi(_ snapshot: ActionUISnapshot, _ assertion: ActionStateAssertion)
            -> ActionStateReceipt? {
            let check = ActionStateCheck(snapshotID: snapshot.id, index: 1, role: "AXCheckBox", label: "Wi-Fi",
                                         assertion: assertion, expectedValue: nil)
            return host.verifyState(check, expecting: "com.apple.Notes")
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
        // The app turns the switch back off while the planner thinks.
        wifi = .off
        expect(verifyWifi(toggled, .on) == nil, "verify_state on re-reads the switch, not the observation")
        wifi = .on
        expect(verifyWifi(toggled, .on)?.assertion == .on, "verify_state on proves the fresh switch state")
        expect(verifyWifi(toggled, .off) == nil, "verify_state off refuses a switch that is on")

        expect(!host.pressMenuItem(path: ["View", "Hide Folders"], snapshotID: toggled.id,
                                   expecting: "com.apple.Notes") && menuPresses.isEmpty,
               "an unlisted menu path never reaches the target")
        expect(host.pressMenuItem(path: ["view", "show folders"], snapshotID: toggled.id,
                                  expecting: "com.apple.Notes")
               && menuPresses == [["View", "Show Folders"]] && invalidated == [500],
               "a background menu command uses the captured path and invalidates the cache")
        guard let afterMenu = host.uiSnapshot()
        else { expect(false, "the tree is re-observed after a menu command"); return }
        menuResult = .refused
        expect(!host.pressMenuItem(path: ["Format", "Checklist"], snapshotID: afterMenu.id,
                                   expecting: "com.apple.Notes") && host.actionFailureReason == nil,
               "a live refusal is recoverable")

        // Busy window: partial native tree, then sticky find scope.
        complete = false
        guard let partial = host.uiSnapshot()
        else { expect(false, "a partial native tree is observed, not dropped"); return }
        expect(partial.source == .native && !partial.complete && partial.scope == nil && partial.menuBar != nil,
               "a busy window is returned partial with its menu bar")
        expect(!host.pressElement(index: 2, snapshotID: partial.id, label: "About", role: "AXButton",
                                  expecting: "com.apple.Notes") && presses.isEmpty,
               "a partial tree authorizes no background press")
        expect(setWifi(partial, .off) == .stale, "a partial tree authorizes no background set_ui")
        expect(!host.findUI(text: "x", expecting: "com.apple.Notes"), "a too-short query stores nothing")
        expect(host.findUI(text: "Downloads", expecting: "com.apple.Notes"),
               "find_ui stores a query for the routed native window")
        guard let scoped = host.uiSnapshot() else { expect(false, "the find-scoped tree is observed"); return }
        expect(scoped.isFindScoped && scoped.complete && scoped.scope?.query == "Downloads"
               && finds == ["Downloads"] && scoped.menuBar != nil,
               "a partial walk is replaced by the find-scoped walk")
        expect(!host.pressElement(index: 2, snapshotID: scoped.id, label: "Downloads Folder", role: "AXButton",
                                  expecting: "com.apple.Notes") && presses.isEmpty,
               "a find-scoped press without a state readback is refused before acting")
        expect(host.typeText("hello", target: ActionTextTarget(
                snapshotID: scoped.id, index: 3, role: "AXTextArea", label: "Body"),
                             expecting: "com.apple.Notes") == nil,
               "a find-scoped tree authorizes no background text")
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
        expect(!host.findUI(text: "Downloads", expecting: "com.apple.Notes") || host.actionFailureReason == nil,
               "a new session drops the route and its find query")
        host.endActionInputSession()
    }
}

private extension Result where Failure == ActionPlanError {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
#endif
