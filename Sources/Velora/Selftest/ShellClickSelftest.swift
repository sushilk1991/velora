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

    /// `root` in a window with the production shell chrome, ordered in at
    /// alpha 0 so nothing shows.
    private static func clickWindow<Root: View>(_ root: Root, size: NSSize) -> NSWindow {
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = KeyShellWindow(contentViewController: hosting)
        MainWindowController.applyShellChrome(to: window, title: "Selftest")
        window.setContentSize(size)
        window.alphaValue = 0
        window.orderFrontRegardless()
        settle(window, 0.6)
        return window
    }

    private static func settle(_ window: NSWindow, _ seconds: TimeInterval = 0.3) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// A left click at `point` (window coordinates), queued and dequeued so
    /// `NSApp.currentEvent` is the click while the window dispatches it.
    private static func click(_ window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            else { continue }
            NSApplication.shared.postEvent(event, atStart: true)
            let mask: NSEvent.EventTypeMask = type == .leftMouseDown ? .leftMouseDown : .leftMouseUp
            if let queued = NSApplication.shared.nextEvent(
                matching: mask, until: Date(), inMode: .default, dequeue: true) {
                window.sendEvent(queued)
            }
        }
        settle(window)
    }

    private static func triggers<Trigger: ShellTriggerView>(
        _ type: Trigger.Type, in view: NSView?
    ) -> [Trigger] {
        guard let view else { return [] }
        let own = (view as? Trigger).map { [$0] } ?? []
        return own + view.subviews.flatMap { triggers(type, in: $0) }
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
        if trigger.visibleRect.height < trigger.bounds.height {
            trigger.scrollToVisible(trigger.bounds)
            settle(window)
        }
        let point = trigger.convert(NSPoint(x: trigger.bounds.midX, y: trigger.bounds.midY), to: nil)
        let hit = frame.hitTest(frame.convert(point, from: nil))
        expect(hit === trigger,
               "a click on \(name) lands on its trigger view (hit \(hit.map { String(describing: type(of: $0)) } ?? "nothing"))")
        expect(!trigger.mouseDownCanMoveWindow && trigger.acceptsFirstMouse(for: nil),
               "\(name) never starts a window drag and takes the first click on an inactive window")
        click(window, at: point)
        return window.frame.height - point.y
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
                                VeloraSegmented(
                                    "Range", selection: $probe.segment,
                                    options: [(0, "One"), (1, "Two"), (2, "Three")])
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
        let window = clickWindow(Header(probe: probe), size: NSSize(width: 1180, height: 760))
        defer { window.close() }

        // The ⋯ menu: the click builds the menu and hands it to AppKit.
        var shown: [NSMenu] = []
        guard let menu = triggers(ActionMenuTriggerView.self, in: window.contentView).first else {
            expect(false, "the header holds a ⋯ trigger")
            return
        }
        menu.present = { _, built in shown.append(built) }
        let fromTop = clickTrigger(menu, "the header ⋯")
        expect(fromTop < WindowShellMetrics.trafficLightClearance,
               "the header ⋯ sits in the title band (click \(Int(fromTop)) pt from the top)")
        expect(shown.count == 1 && shown.first?.items.map(\.title) == ["Run"],
               "one click on ⋯ in the title band opens its menu (opened \(shown.count))")
        shown.first?.performActionForItem(at: 0)
        expect(probe.fired == 1_000, "choosing the menu's entry runs it")
        probe.fired = 0

        // The capsule chooser.
        var chooserMenus = 0
        if let chooser = triggers(CapsuleMenuTriggerNSView<Int>.self, in: window.contentView).first {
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
            for child in (node.accessibilityChildren?() ?? nil) ?? [] {
                if let found = element(label, in: child as AnyObject) {
                    return found
                }
            }
            return nil
        }
        func clickElement(_ label: String) {
            guard let node = element(label, in: content) else {
                expect(false, "the header holds \(label)")
                return
            }
            let frame = window.convertFromScreen(node.accessibilityFrame?() ?? .zero)
            click(window, at: NSPoint(x: frame.midX, y: frame.midY))
        }
        clickElement("Quiet")
        expect(probe.fired == 1, "a quiet capsule button in the title band fires on one click (got \(probe.fired))")
        clickElement("Primary")
        expect(probe.fired == 11, "a primary capsule button in the title band fires on one click (got \(probe.fired))")
        clickElement("Three")
        expect(probe.segment == 2, "a segment of the range picker in the title band selects on one click (got \(probe.segment))")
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
        expect(menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
                == ["Duplicate", "Revert", "—", "Re-transcribe", "Delete…"],
               "dividers at the ends and next to a dropped entry collapse (got \(menu.items.map(\.title)))")
        expect(!menu.autoenablesItems && menu.items[0].isEnabled && !menu.items[1].isEnabled,
               "each entry carries its own enabled state")
        expect(menu.items[0].image != nil, "an entry's symbol is its image")
        let delete = menu.items[4]
        let colour = delete.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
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
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-modes-clicks-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let selection = MainWindowSelection()
        let root = WindowShell {
            Color.clear
        } detail: {
            ModesSettingsView(supervisor: nil, selection: selection, directory: directory)
        }
        let window = clickWindow(root, size: NSSize(width: 1180, height: 760))
        defer { window.close() }

        // ⋯: the open mode's actions.
        var menus: [NSMenu] = []
        let menuTriggers = triggers(ActionMenuTriggerView.self, in: window.contentView)
        guard let actions = menuTriggers.first(where: { $0.label == L10n.text("Mode actions") }) else {
            expect(false, "the Modes header holds the ⋯ trigger (found \(menuTriggers.map(\.label)))")
            return
        }
        actions.present = { _, menu in menus.append(menu) }
        let fromTop = clickTrigger(actions, "Modes ⋯")
        expect(fromTop < WindowShellMetrics.trafficLightClearance,
               "Modes ⋯ sits in the title band (click \(Int(fromTop)) pt from the top)")
        let titles = menus.first?.items.map { $0.isSeparatorItem ? "—" : $0.title } ?? []
        expect(menus.count == 1 && titles == [
                   L10n.text("Duplicate"), L10n.text("Export…"), L10n.text("Revert"), "—",
                   L10n.text("Reset to default…"), "—", L10n.text("Set as default"),
               ],
               "one click on Modes ⋯ opens the mode's menu (opened \(menus.count): \(titles))")
        let before = selection.openModes?.modes.count ?? 0
        menus.first?.performActionForItem(at: 0)
        settle(window)
        expect(before > 0 && selection.openModes?.modes.count == before + 1,
               "Duplicate from the ⋯ menu adds a mode (\(before) → \(selection.openModes?.modes.count ?? 0))")

        // + New mode and + Add app or site: popovers from inside scroll views.
        for label in [L10n.text("New mode"), L10n.text("Add app or site")] {
            let popoverTriggers = triggers(VeloraPopoverTriggerView.self, in: window.contentView)
            guard let trigger = popoverTriggers.first(where: { $0.label == label }) else {
                expect(false, "Modes holds the \(label) trigger (found \(popoverTriggers.map(\.label)))")
                continue
            }
            var popovers: [NSPopover] = []
            trigger.present = { _, popover in popovers.append(popover) }
            expect(trigger.enclosingScrollView != nil, "\(label) sits inside a scroll view")
            clickTrigger(trigger, label)
            let content = popovers.first?.contentViewController?.view
            content?.layoutSubtreeIfNeeded()
            expect(popovers.count == 1 && trigger.isPresented,
                   "one click on \(label) opens its popover (opened \(popovers.count))")
            expect((content?.fittingSize.width ?? 0) > 100 && (content?.fittingSize.height ?? 0) > 40,
                   "the \(label) popover has its content (size \(String(describing: content?.fittingSize)))")
            // Closing it, as a click outside does, lets the next click open it again.
            if let popover = popovers.first {
                trigger.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: popover))
            }
            settle(window)
            expect(!trigger.isPresented && trigger.popover == nil, "closing the \(label) popover clears its state")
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
        let supervisor = EngineSupervisor()  // never started
        let processor = MeetingProcessor(supervisor: supervisor, store: meetings)
        let coordinator = MeetingCoordinator(
            store: meetings, processor: processor, sounds: SoundPlayer(), foregroundBusy: { true })

        let meetingsWindow = clickWindow(
            WindowShell {
                Color.clear
            } detail: {
                MeetingsSettingsView(model: model, coordinator: coordinator, processor: processor, store: meetings)
            },
            size: NSSize(width: 1180, height: 760))
        defer { meetingsWindow.close() }

        let gears = triggers(VeloraPopoverTriggerView.self, in: meetingsWindow.contentView)
        if let gear = gears.first(where: { $0.label == "Meeting settings" }) {
            var popovers: [NSPopover] = []
            gear.present = { _, popover in popovers.append(popover) }
            let fromTop = clickTrigger(gear, "the Meetings gear")
            expect(fromTop < WindowShellMetrics.trafficLightClearance,
                   "the Meetings gear sits in the title band (click \(Int(fromTop)) pt from the top)")
            let content = popovers.first?.contentViewController?.view
            content?.layoutSubtreeIfNeeded()
            expect(popovers.count == 1 && (content?.fittingSize.height ?? 0) > 100,
                   "one click on the Meetings gear opens the meeting settings (opened \(popovers.count))")
            if let popover = popovers.first {
                gear.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: popover))
            }
        } else {
            expect(false, "the Meetings header holds the gear trigger (found \(gears.map(\.label)))")
        }
        clickMenu(in: meetingsWindow, label: "Meeting actions", expecting: ["Import Recording…"])

        let dictionaryWindow = clickWindow(
            WindowShell {
                Color.clear
            } detail: {
                DictionarySettingsView(model: model)
            },
            size: NSSize(width: 1180, height: 760))
        defer { dictionaryWindow.close() }
        clickMenu(
            in: dictionaryWindow, label: "Dictionary actions",
            expecting: ["Import Dictionary…", "Export Dictionary…"])
    }

    /// Clicks the ⋯ trigger named `label` and checks the menu it builds.
    private static func clickMenu(in window: NSWindow, label: String, expecting titles: [String]) {
        let found = triggers(ActionMenuTriggerView.self, in: window.contentView)
        guard let trigger = found.first(where: { $0.label == label }) else {
            expect(false, "the header holds the \(label) trigger (found \(found.map(\.label)))")
            return
        }
        var menus: [NSMenu] = []
        trigger.present = { _, menu in menus.append(menu) }
        let fromTop = clickTrigger(trigger, label)
        expect(fromTop < WindowShellMetrics.trafficLightClearance,
               "\(label) sits in the title band (click \(Int(fromTop)) pt from the top)")
        expect(menus.count == 1 && menus.first?.items.map(\.title) == titles,
               "one click on \(label) opens its menu (opened \(menus.count): \(menus.first?.items.map(\.title) ?? []))")
    }
}
#endif
