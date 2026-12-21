import AppKit
import SwiftUI

// Menus and popovers opened by an AppKit view's own `mouseDown`.
//
// The shell window has a full-size content view under a unified toolbar and
// moves by its background (`MainWindowController.applyShellChrome`). A
// SwiftUI `Menu` or `.popover` there depends on SwiftUI's gesture reaching
// the control and on the app being active when it presents; when either
// fails the click does nothing at all. A trigger view takes the click
// itself, never offers it to the window as a drag, accepts it as the first
// click on an inactive window, and brings the app forward before it opens
// an `NSMenu` or `NSPopover`.

// MARK: - Menu entries

/// One entry of an actions menu: an action, a submenu or a divider.
struct ActionMenuItem {
    enum Kind {
        case action(() -> Void)
        case submenu([ActionMenuItem])
        case divider
    }

    var title: String
    var symbol: String?
    var isEnabled = true
    var isDestructive = false
    var isChecked = false
    var kind: Kind

    init(
        _ title: String, symbol: String? = nil, enabled: Bool = true,
        destructive: Bool = false, checked: Bool = false, action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.isEnabled = enabled
        self.isDestructive = destructive
        self.isChecked = checked
        self.kind = .action(action)
    }

    private init(title: String, symbol: String?, kind: Kind) {
        self.title = title
        self.symbol = symbol
        self.kind = kind
    }

    static var divider: ActionMenuItem {
        ActionMenuItem(title: "", symbol: nil, kind: .divider)
    }

    static func submenu(
        _ title: String, symbol: String? = nil, @ActionMenuBuilder items: () -> [ActionMenuItem]
    ) -> ActionMenuItem {
        ActionMenuItem(title: title, symbol: symbol, kind: .submenu(items()))
    }

    var isDivider: Bool {
        if case .divider = kind { return true }
        return false
    }
}

/// Lists a menu's entries with `if`, `if/else` and `for`, as a view builder
/// lists views.
@resultBuilder
enum ActionMenuBuilder {
    static func buildExpression(_ item: ActionMenuItem) -> [ActionMenuItem] { [item] }
    static func buildExpression(_ items: [ActionMenuItem]) -> [ActionMenuItem] { items }
    static func buildBlock(_ parts: [ActionMenuItem]...) -> [ActionMenuItem] { parts.flatMap { $0 } }
    static func buildOptional(_ part: [ActionMenuItem]?) -> [ActionMenuItem] { part ?? [] }
    static func buildEither(first part: [ActionMenuItem]) -> [ActionMenuItem] { part }
    static func buildEither(second part: [ActionMenuItem]) -> [ActionMenuItem] { part }
    static func buildArray(_ parts: [[ActionMenuItem]]) -> [ActionMenuItem] { parts.flatMap { $0 } }
}

/// Builds the `NSMenu` for a list of entries.
enum ActionMenu {
    /// Dividers never open, close or double the menu, whatever conditional
    /// entries around them dropped out.
    static func tidied(_ items: [ActionMenuItem]) -> [ActionMenuItem] {
        var result: [ActionMenuItem] = []
        for item in items {
            if item.isDivider, result.last?.isDivider ?? true {
                continue
            }
            result.append(item)
        }
        if result.last?.isDivider == true {
            result.removeLast()
        }
        return result
    }

    static func menu(title: String, items: [ActionMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        // Each entry says whether it is enabled; AppKit must not decide
        // from the responder chain.
        menu.autoenablesItems = false
        for item in tidied(items) {
            menu.addItem(entry(for: item))
        }
        return menu
    }

    private static func entry(for item: ActionMenuItem) -> NSMenuItem {
        switch item.kind {
        case .divider:
            return .separator()
        case .submenu(let children):
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            entry.image = image(item.symbol)
            entry.submenu = menu(title: item.title, items: children)
            entry.isEnabled = item.isEnabled && !children.isEmpty
            return entry
        case .action(let action):
            let entry = ActionMenuEntry(title: item.title, run: action)
            entry.image = image(item.symbol)
            entry.isEnabled = item.isEnabled
            entry.state = item.isChecked ? .on : .off
            if item.isDestructive, item.isEnabled {
                entry.attributedTitle = NSAttributedString(
                    string: item.title,
                    attributes: [
                        .foregroundColor: NSColor.systemRed,
                        .font: NSFont.menuFont(ofSize: 0),
                    ])
            }
            return entry
        }
    }

    private static func image(_ symbol: String?) -> NSImage? {
        symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }
}

/// A menu item that is its own target and holds its action.
private final class ActionMenuEntry: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(pick), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) {
        fatalError("ActionMenuEntry is built in code")
    }

    @objc private func pick() {
        run()
    }
}

// MARK: - Trigger views

/// The click target both triggers share. It sits over a SwiftUI face that
/// draws the control, and takes the mouse for it.
class ShellTriggerView: NSView {
    var label = ""
    var isTriggerEnabled = true
    var onHoverChange: (Bool) -> Void = { _ in }
    var onPressedChange: (Bool) -> Void = { _ in }
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    /// Never the start of a window drag: the shell moves by its background,
    /// and a click offered to the window as a drag never reaches the view.
    override var mouseDownCanMoveWindow: Bool { false }

    /// The click that brings an inactive window forward also opens the menu.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isTriggerEnabled ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isTriggerEnabled else {
            super.mouseDown(with: event)
            return
        }
        trigger()
    }

    /// Opens what this view opens. Subclasses override.
    func trigger() {}

    /// A menu or transient popover opened by an inactive app closes at
    /// once, so the app and this window come forward first.
    func bringForward() {
        guard let window else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKey()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            onHoverChange(false)
        }
    }
}

/// Opens an actions menu under itself on `mouseDown`.
final class ActionMenuTriggerView: ShellTriggerView {
    /// Read at the click, so the menu always shows the current entries.
    var items: () -> [ActionMenuItem] = { [] }
    /// The AppKit call that shows the menu; a test swaps it to see the menu
    /// a click built without putting one on screen.
    var present: (ActionMenuTriggerView, NSMenu) -> Void = { view, menu in
        view.bringForward()
        _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    override func trigger() {
        let entries = items()
        guard !ActionMenu.tidied(entries).isEmpty else { return }
        onPressedChange(true)
        defer { onPressedChange(false) }
        present(self, ActionMenu.menu(title: label, items: entries))
    }

    // Keyboard: a Tab stop only under Full Keyboard Access, as a button is;
    // Space, Return and ↓ open the menu.
    override var acceptsFirstResponder: Bool {
        isTriggerEnabled && NSApplication.shared.isFullKeyboardAccessEnabled
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49, 36, 76, 125:  // Space, Return, Enter, ↓
            trigger()
        default:
            super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .menuButton }
    override func accessibilityLabel() -> String? { label }
    override func isAccessibilityEnabled() -> Bool { isTriggerEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard isTriggerEnabled else { return false }
        trigger()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        accessibilityPerformPress()
    }
}

private struct ActionMenuTrigger: NSViewRepresentable {
    let label: String
    let isEnabled: Bool
    let items: () -> [ActionMenuItem]
    let onPressedChange: (Bool) -> Void

    func makeNSView(context: Context) -> ActionMenuTriggerView {
        let view = ActionMenuTriggerView()
        view.focusRingType = .default
        update(view)
        return view
    }

    func updateNSView(_ nsView: ActionMenuTriggerView, context: Context) {
        update(nsView)
    }

    private func update(_ view: ActionMenuTriggerView) {
        view.label = label
        view.isTriggerEnabled = isEnabled
        view.items = items
        view.onPressedChange = onPressedChange
    }
}

// MARK: - Header menu

/// The ⋯ actions menu of a pane header or a row: an ellipsis on the quiet
/// 28 pt capsule (`CapsuleButtonStyle`'s look), opening an `NSMenu` of
/// `ActionMenuItem`s. `label` names it for VoiceOver and the tooltip.
///
///     HeaderMenu(actions: "Mode actions") {
///         ActionMenuItem("Duplicate") { duplicate() }
///         ActionMenuItem.divider
///         ActionMenuItem("Delete…", enabled: canDelete, destructive: true) { askDelete() }
///     }
struct HeaderMenu: View {
    private let label: String
    private let items: () -> [ActionMenuItem]

    @Environment(\.isEnabled) private var isEnabled
    @State private var isPressed = false

    private static var height: CGFloat { 28 }
    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .circular)
    }

    init(actions label: String, @ActionMenuBuilder items: @escaping () -> [ActionMenuItem]) {
        self.label = label
        self.items = items
    }

    var body: some View {
        Image(systemName: "ellipsis.circle")
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, VeloraSpacing.m)
            .frame(height: Self.height)
            .background(
                Self.shape.fill(isPressed ? Color.primary.opacity(0.16) : VeloraPanel.selection))
            .opacity(isEnabled ? 1 : 0.4)
            .fixedSize()
            .accessibilityHidden(true)
            // The trigger is the control: it takes the click and is the
            // element VoiceOver and Full Keyboard Access reach.
            .overlay(
                ActionMenuTrigger(
                    label: label, isEnabled: isEnabled, items: items,
                    onPressedChange: { isPressed = $0 }))
            .help(label)
    }
}

// MARK: - Popover trigger

/// Shows an `NSPopover` anchored to itself. It covers the SwiftUI button
/// that draws the control and takes that button's clicks; the button stays
/// underneath for the keyboard and VoiceOver, which set `isPresented`.
final class VeloraPopoverTriggerView: ShellTriggerView, NSPopoverDelegate {
    var isPresented = false
    var setPresented: (Bool) -> Void = { _ in }
    var edge = NSRectEdge.maxY
    /// The popover's content, wrapped for the hosting controller.
    var content: () -> AnyView = { AnyView(EmptyView()) }
    /// The AppKit call that shows the popover; a test swaps it to keep the
    /// popover off screen.
    var present: (VeloraPopoverTriggerView, NSPopover) -> Void = { view, popover in
        view.bringForward()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: view.edge)
    }

    private(set) var popover: NSPopover?
    private var closedAt = Date.distantPast
    /// A click on the trigger while its popover is open closes the popover
    /// first (it is transient); the same click must not open it again.
    private static let reopenGuard: TimeInterval = 0.25

    override func trigger() {
        guard Date().timeIntervalSince(closedAt) > Self.reopenGuard else { return }
        setPresented(!isPresented)
    }

    /// Brings the popover in line with `isPresented` and refreshes what it
    /// shows. Called on every SwiftUI update of the control.
    func sync() {
        if isPresented {
            if let popover {
                (popover.contentViewController as? NSHostingController<AnyView>)?.rootView = content()
            } else if window != nil {
                show()
            }
        } else if let popover {
            self.popover = nil
            popover.close()
        }
    }

    private func show() {
        let hosting = NSHostingController(rootView: content())
        hosting.sizingOptions = .preferredContentSize
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = hosting
        // The popover follows the window it opens from, not the system.
        popover.appearance = effectiveAppearance
        self.popover = popover
        present(self, popover)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            popover?.close()
        } else {
            sync()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // A close this view asked for already cleared `popover`.
        guard popover != nil, (notification.object as? NSPopover) === popover else { return }
        closedAt = Date()
        popover = nil
        if isPresented {
            isPresented = false
            setPresented(false)
        }
    }
}

private struct VeloraPopoverTrigger<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let label: String
    let arrowEdge: Edge
    let isEnabled: Bool
    let tint: Color
    let locale: Locale
    let onHoverChange: (Bool) -> Void
    let content: () -> Content

    func makeNSView(context: Context) -> VeloraPopoverTriggerView {
        let view = VeloraPopoverTriggerView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: VeloraPopoverTriggerView, context: Context) {
        update(nsView)
    }

    static func dismantleNSView(_ nsView: VeloraPopoverTriggerView, coordinator: ()) {
        nsView.popover?.close()
    }

    private func update(_ view: VeloraPopoverTriggerView) {
        view.label = label
        view.isTriggerEnabled = isEnabled
        view.onHoverChange = onHoverChange
        view.edge = Self.rectEdge(arrowEdge)
        view.isPresented = isPresented
        let binding = $isPresented
        view.setPresented = { binding.wrappedValue = $0 }
        // A hosting controller starts a fresh environment: hand on the
        // accent and the interface language the window's content has.
        let tint = tint
        let locale = locale
        let content = content
        view.content = { AnyView(content().tint(tint).environment(\.locale, locale)) }
        view.sync()
    }

    /// The edge of the control the popover opens from.
    private static func rectEdge(_ edge: Edge) -> NSRectEdge {
        switch edge {
        case .top: return .minY
        case .bottom: return .maxY
        case .leading: return .minX
        case .trailing: return .maxX
        }
    }
}

private struct VeloraPopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let label: String
    let arrowEdge: Edge
    let onHoverChange: (Bool) -> Void
    let popoverContent: () -> PopoverContent

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content.overlay(
            VeloraPopoverTrigger(
                isPresented: $isPresented, label: label, arrowEdge: arrowEdge,
                isEnabled: isEnabled, tint: VeloraBrand.accent, locale: locale,
                onHoverChange: onHoverChange, content: popoverContent)
            // The button underneath is the accessible control.
            .accessibilityHidden(true))
    }
}

extension View {
    /// `.popover` for a button in the shell window: an `NSPopover` anchored
    /// to an AppKit view that takes the button's clicks. Put it on the
    /// button whose action sets `isPresented`; the keyboard and VoiceOver
    /// still press that button. `label` names the trigger for tests.
    ///
    ///     Button { showsPicker = true } label: { AddChip() }
    ///         .buttonStyle(.plain)
    ///         .veloraPopover(isPresented: $showsPicker, label: "Add app or site") { picker }
    func veloraPopover<PopoverContent: View>(
        isPresented: Binding<Bool>, label: String, arrowEdge: Edge = .bottom,
        onHoverChange: @escaping (Bool) -> Void = { _ in },
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        modifier(VeloraPopoverModifier(
            isPresented: isPresented, label: label, arrowEdge: arrowEdge,
            onHoverChange: onHoverChange, popoverContent: content))
    }
}
