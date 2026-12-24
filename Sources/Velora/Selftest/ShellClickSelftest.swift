// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation
import SwiftUI

/// The shell window's chrome on a window that reports itself key, so AppKit
/// routes a click as it does in the frontmost window. A selftest window can
/// never be key for real: the run must not take focus from the owner's app.
private final class KeyShellWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// Real mouse clicks, dispatched through `NSWindow.sendEvent`, on the
/// controls of the shell window: the ⋯ menus and the header buttons in the
/// 52 pt title band, and the popover buttons inside the panes' scroll views.
/// 0.44.0 shipped with `+ New mode` and ⋯ reported dead to a click.
extension Selftest {

    static func testShellClicks() {
        testTitleBandButtons()
        testActionMenuEntries()
        testModesClicks()
        testMeetingsAndDictionaryClicks()
    }

    // MARK: - Harness

    /// `root` in a 1180 × 760 window with the production shell chrome,
    /// ordered in at alpha 0 so nothing shows.
    private static func clickWindow<Root: View>(_ root: Root) -> NSWindow {
        let window = KeyShellWindow(contentViewController: MainWindowController.shellHosting(root))
        MainWindowController.applyShellChrome(to: window, title: "Selftest")
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.alphaValue = 0
        window.orderFrontRegardless()
        // macOS 26 drops every click sent before the run loop first turns.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        return window
    }

    /// A left click at `point` (window coordinates), queued and dequeued so
    /// `NSApp.currentEvent` is the click while the window dispatches it.
    private static func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)
            else { continue }
            NSApplication.shared.postEvent(event, atStart: true)
            let mask: NSEvent.EventTypeMask = type == .leftMouseDown ? .leftMouseDown : .leftMouseUp
            if let queued = NSApplication.shared.nextEvent(matching: mask, until: Date(), inMode: .default, dequeue: true) {
                window.sendEvent(queued)
            }
        }
    }

    private static func triggers<Trigger: ShellTriggerView>(_ type: Trigger.Type, in view: NSView?) -> [Trigger] {
        guard let view else { return [] }
        return ((view as? Trigger).map { [$0] } ?? []) + view.subviews.flatMap { triggers(type, in: $0) }
    }

    /// The first `type` trigger labelled `label` once SwiftUI has built it;
    /// nil, with a failed check listing the labels found, if it never shows.
    private static func shellTrigger<Trigger: ShellTriggerView>(
        _ type: Trigger.Type, _ label: String?, in window: NSWindow, file: String = #fileID, line: Int = #line
    ) -> Trigger? {
        var found: [Trigger] = []
        let matches = { (trigger: Trigger) in label.map { trigger.label == $0 } ?? true }
        waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            found = triggers(type, in: window.contentView)
            return found.contains(where: matches)
        }
        guard let trigger = found.first(where: matches) else {
            expect(false, "the window holds the \(label ?? "\(type)") trigger (found \(found.map(\.label)))",
                   file: file, line: line)
            return nil
        }
        return trigger
    }

    /// Clicks the middle of `trigger` after checking the click can reach
    /// it: it is the view the window hit-tests there (nothing of the title
    /// bar, toolbar or a scroll view sits over it), it never hands the
    /// click to the window as a drag, and it takes the first click on an
    /// inactive window. Returns the distance of the click from the window's
    /// top edge.
    @discardableResult
    private static func clickTrigger(_ trigger: ShellTriggerView, _ name: String) -> CGFloat {
        guard let window = trigger.window, let frame = window.contentView?.superview else {
            expect(false, "\(name) is in a window")
            return 0
        }
        // Clear of the scroll view's foot too: macOS 26 takes no clicks there.
        trigger.scrollToVisible(trigger.bounds.insetBy(dx: 0, dy: -WindowShellMetrics.scrollFoot))
        var point = NSPoint.zero
        var hit: NSView?
        waitUntil(timeout: 1) {
            window.contentView?.layoutSubtreeIfNeeded()
            point = trigger.convert(NSPoint(x: trigger.bounds.midX, y: trigger.bounds.midY), to: nil)
            hit = frame.hitTest(frame.convert(point, from: nil))
            return hit === trigger
        }
        expect(hit === trigger,
               "a click on \(name) lands on its trigger view (hit \(hit.map { String(describing: type(of: $0)) } ?? "nothing"))")
        expect(!trigger.mouseDownCanMoveWindow && trigger.acceptsFirstMouse(for: nil),
               "\(name) never starts a window drag and takes the first click on an inactive window")
        click(window, at: point)
        return window.frame.height - point.y
    }

    /// Clicks `trigger`, a ⋯ in the title band, and returns the menus it opened.
    private static func clickMenuTrigger(_ trigger: ActionMenuTriggerView, _ name: String) -> [NSMenu] {
        var menus: [NSMenu] = []
        trigger.present = { _, menu in menus.append(menu) }
        let fromTop = clickTrigger(trigger, name)
        expect(fromTop < WindowShellMetrics.trafficLightClearance,
               "\(name) sits in the title band (click \(Int(fromTop)) pt from the top)")
        return menus
    }

    /// Clicks `trigger` and checks its popover opens with content, then
    /// closes it as a click outside does.
    private static func clickPopoverTrigger(_ trigger: VeloraPopoverTriggerView, _ name: String, minimum: NSSize) -> CGFloat {
        var popovers: [NSPopover] = []
        trigger.present = { _, popover in popovers.append(popover) }
        let fromTop = clickTrigger(trigger, name)
        waitUntil { !popovers.isEmpty }
        let content = popovers.first?.contentViewController?.view
        content?.layoutSubtreeIfNeeded()
        let size = content?.fittingSize ?? .zero
        expect(popovers.count == 1 && trigger.isPresented, "one click on \(name) opens its popover (opened \(popovers.count))")
        expect(size.width > minimum.width && size.height > minimum.height, "the \(name) popover has its content (size \(size))")
        if let popover = popovers.first {
            trigger.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: popover))
        }
        expect(waitUntil { !trigger.isPresented && trigger.popover == nil }, "closing the \(name) popover clears its state")
        return fromTop
    }

    // MARK: - Title band

    /// Every kind of control a pane header holds takes a click in the title
    /// band, under the unified toolbar of a window that moves by its
    /// background: the two capsule buttons, the range picker, the capsule
    /// chooser and the ⋯ menu.
    private static func testTitleBandButtons() {
        final class Probe: ObservableObject {
            @Published var fired = 0
            @Published var segment = 0
        }
        struct Header: View {
            @ObservedObject var probe: Probe

            var body: some View {
                WindowShell {
                    Color.clear
                } detail: {
                    VStack(alignment: .leading, spacing: 0) {
                        PaneHeader(title: "Clicks") {
                            HStack(spacing: VeloraSpacing.s) {
                                Button("Quiet") { probe.fired += 1 }
                                    .buttonStyle(.capsule)
                                    .accessibilityIdentifier("quiet")
                                Button("Primary") { probe.fired += 10 }
                                    .buttonStyle(.primaryCapsule)
                                VeloraSegmented("Range", selection: $probe.segment, options: [(0, "One"), (1, "Two"), (2, "Three")])
                                CapsuleOptionMenu(
                                    "Chooser", title: "All Apps",
                                    items: [CapsuleMenuItem(1, title: "Notes"), CapsuleMenuItem(2, title: "Mail")],
                                    selected: nil
                                ) { probe.fired += 100 * $0 }
                                HeaderMenu(actions: "Header actions") {
                                    ActionMenuItem("Run") { probe.fired += 1_000 }
                                }
                            }
                        }
                        Spacer()
                    }
                }
            }
        }

        let probe = Probe()
        let window = clickWindow(Header(probe: probe))
        defer { window.close() }
        guard let menu = shellTrigger(ActionMenuTriggerView.self, nil, in: window) else { return }
        let shown = clickMenuTrigger(menu, "the header ⋯")
        expect(shown.count == 1 && shown.first?.items.map(\.title) == ["Run"],
               "one click on ⋯ in the title band opens its menu (opened \(shown.count))")
        shown.first?.performActionForItem(at: 0)
        expect(probe.fired == 1_000, "choosing the menu's entry runs it")
        probe.fired = 0

        var chooserMenus = 0
        if let chooser = shellTrigger(CapsuleMenuTriggerNSView<Int>.self, nil, in: window) {
            chooser.present = { _, _ in chooserMenus += 1 }
            clickTrigger(chooser, "the capsule chooser")
        }
        expect(chooserMenus == 1, "one click on a capsule chooser in the title band opens its menu")

        // SwiftUI buttons and the segmented range picker, found by their
        // place in the header: each is clicked at its own middle.
        guard enableSwiftUIAccessibilityTree(), let content = window.contentView else {
            print("skip: title-band button clicks need an Accessibility-trusted process")
            return
        }
        func element(_ label: String, in node: AnyObject) -> AnyObject? {
            if (node.accessibilityLabel?() ?? nil) == label, node.accessibilityRole?() != .staticText {
                return node
            }
            return ((node.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap { element(label, in: $0 as AnyObject) }.first
        }
        let controls: [(label: String, done: () -> Bool, what: String)] = [
            ("Quiet", { probe.fired == 1 }, "a quiet capsule button in the title band fires on one click"),
            ("Primary", { probe.fired == 11 }, "a primary capsule button in the title band fires on one click"),
            ("Three", { probe.segment == 2 }, "a segment of the range picker in the title band selects on one click"),
        ]
        for control in controls {
            var node: AnyObject?
            guard waitUntil({ node = element(control.label, in: content); return node != nil }), let node else {
                expect(false, "the header holds \(control.label)")
                continue
            }
            let frame = window.convertFromScreen(node.accessibilityFrame?() ?? .zero)
            click(window, at: NSPoint(x: frame.midX, y: frame.midY))
            expect(waitUntil(control.done), "\(control.what) (fired \(probe.fired), segment \(probe.segment))")
        }
    }

    // MARK: - Menu entries

    /// The menu AppKit shows for a list of entries: enabled and disabled
    /// actions, a destructive one, a checked one, a submenu, and dividers
    /// that never open, close or double the menu.
    private static func testActionMenuEntries() {
        var ran: [String] = []
        @ActionMenuBuilder func entries(extra: Bool) -> [ActionMenuItem] {
            ActionMenuItem.divider
            ActionMenuItem("Duplicate", symbol: "plus.square.on.square") { ran.append("duplicate") }
            ActionMenuItem("Revert", enabled: false) { ran.append("revert") }
            ActionMenuItem.divider
            if extra {
                ActionMenuItem("Extra") { ran.append("extra") }
            }
            ActionMenuItem.divider
            ActionMenuItem.submenu("Re-transcribe") {
                for name in ["Small", "Large"] {
                    ActionMenuItem(name, checked: name == "Large") { ran.append(name) }
                }
            }
            ActionMenuItem("Delete…", destructive: true) { ran.append("delete") }
            ActionMenuItem.divider
        }

        let menu = ActionMenu.menu(title: "Actions", items: entries(extra: false))
        expect(menu.items.map { $0.isSeparatorItem ? "—" : $0.title } == ["Duplicate", "Revert", "—", "Re-transcribe", "Delete…"],
               "dividers at the ends and next to a dropped entry collapse (got \(menu.items.map(\.title)))")
        expect(!menu.autoenablesItems && menu.items[0].isEnabled && !menu.items[1].isEnabled,
               "each entry carries its own enabled state")
        expect(menu.items[0].image != nil, "an entry's symbol is its image")
        let colour = menu.items[4].attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        expect(colour == NSColor.systemRed, "a destructive entry reads in red")
        let sub = menu.items[3].submenu
        expect(sub?.items.map(\.title) == ["Small", "Large"] && sub?.items.last?.state == .on,
               "a submenu lists its entries and checks the current one")
        menu.performActionForItem(at: 0)
        sub?.performActionForItem(at: 1)
        menu.performActionForItem(at: 4)
        expect(ran == ["duplicate", "Large", "delete"], "choosing an entry runs its action (ran \(ran))")
        expect(ActionMenu.menu(title: "Actions", items: entries(extra: true)).items.count == 7,
               "a conditional entry joins the menu between its dividers")
    }

    // MARK: - Modes

    /// The Modes pane in the shell: ⋯ in the title band opens the mode's
    /// menu, `+ New mode` at the foot of the rail's scroll view opens the
    /// template list, and `+ Add app or site` inside the canvas's scroll
    /// view opens the picker, each on one click.
    private static func testModesClicks() {
        let selection = MainWindowSelection()
        let window = clickWindow(WindowShell {
            Color.clear
        } detail: {
            ModesSettingsView(supervisor: nil, selection: selection, directory: scratchDirectory("modes-clicks"))
        })
        defer { window.close() }
        guard let actions = shellTrigger(ActionMenuTriggerView.self, L10n.text("Mode actions"), in: window) else { return }
        let menus = clickMenuTrigger(actions, "Modes ⋯")
        let titles = menus.first?.items.map { $0.isSeparatorItem ? "—" : $0.title } ?? []
        let expected = ["Duplicate", "Export…", "Revert", "—", "Reset to default…", "—", "Set as default"]
            .map { $0 == "—" ? $0 : L10n.text($0) }
        expect(menus.count == 1 && titles == expected, "one click on Modes ⋯ opens the mode's menu (opened \(menus.count): \(titles))")
        let before = selection.openModes?.modes.count ?? 0
        menus.first?.performActionForItem(at: 0)
        expect(before > 0 && waitUntil { selection.openModes?.modes.count == before + 1 },
               "Duplicate from the ⋯ menu adds a mode (\(before) → \(selection.openModes?.modes.count ?? 0))")

        // + New mode and + Add app or site: popovers from inside scroll views.
        for label in [L10n.text("New mode"), L10n.text("Add app or site")] {
            guard let trigger = shellTrigger(VeloraPopoverTriggerView.self, label, in: window) else { continue }
            expect(trigger.enclosingScrollView != nil, "\(label) sits inside a scroll view")
            clickPopoverTrigger(trigger, label, minimum: NSSize(width: 100, height: 40))
        }
    }

    // MARK: - Meetings and Dictionary

    /// The Meetings gear and ⋯ and the Dictionary ⋯, all in the title band.
    private static func testMeetingsAndDictionaryClicks() {
        let fixture = DictionaryRepositoryFixture()
        defer { fixture.remove() }
        let repository = makeSyncRepository(fixture)
        let sync = ICloudDictionarySync(
            repository: repository, transport: FakeDictionarySyncTransport(),
            identityURL: fixture.directory.appendingPathComponent("identity"))
        let model = SettingsModel(supervisor: nil, dictionary: repository, dictionarySync: sync)
        let meetings = MeetingStore(
            url: fixture.directory.appendingPathComponent("meetings.sqlite3"),
            filesRoot: fixture.directory.appendingPathComponent("meetings", isDirectory: true))
        let processor = MeetingProcessor(supervisor: EngineSupervisor(), store: meetings)  // never started
        let coordinator = MeetingCoordinator(store: meetings, processor: processor, sounds: SoundPlayer(), foregroundBusy: { true })

        let meetingsWindow = clickWindow(WindowShell {
            Color.clear
        } detail: {
            MeetingsSettingsView(model: model, coordinator: coordinator, processor: processor, store: meetings)
        })
        defer { meetingsWindow.close() }
        if let gear = shellTrigger(VeloraPopoverTriggerView.self, "Meeting settings", in: meetingsWindow) {
            let fromTop = clickPopoverTrigger(gear, "the Meetings gear", minimum: NSSize(width: 0, height: 100))
            expect(fromTop < WindowShellMetrics.trafficLightClearance,
                   "the Meetings gear sits in the title band (click \(Int(fromTop)) pt from the top)")
        }
        clickMenu(in: meetingsWindow, label: "Meeting actions", expecting: ["Import Recording…"])

        let dictionaryWindow = clickWindow(WindowShell {
            Color.clear
        } detail: {
            DictionarySettingsView(model: model)
        })
        defer { dictionaryWindow.close() }
        clickMenu(in: dictionaryWindow, label: "Dictionary actions", expecting: ["Import Dictionary…", "Export Dictionary…"])
    }

    /// Clicks the ⋯ trigger named `label` and checks the menu it builds.
    private static func clickMenu(in window: NSWindow, label: String, expecting titles: [String]) {
        guard let trigger = shellTrigger(ActionMenuTriggerView.self, label, in: window) else { return }
        let menus = clickMenuTrigger(trigger, label)
        expect(menus.count == 1 && menus.first?.items.map(\.title) == titles,
               "one click on \(label) opens its menu (opened \(menus.count): \(menus.first?.items.map(\.title) ?? []))")
    }
}
#endif
