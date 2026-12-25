import AppKit
import SwiftUI

/// Sets `scrollerStyle = .overlay` on the enclosing `NSScrollView` so macOS
/// "Always show scroll bars" doesn't narrow a scrolling pane by 15 pt and
/// shift its cards.
struct OverlayScrollStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        OverlayScrollAnchorView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? OverlayScrollAnchorView)?.applyOverlayStyle()
    }
}

private final class OverlayScrollAnchorView: NSView {
    /// SwiftUI puts the system's style back while it builds the scroll view,
    /// which left a track on the first pane shown: hold it at overlay.
    private var styleHold: NSKeyValueObservation?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        applyOverlayStyle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyOverlayStyle()
    }

    func applyOverlayStyle() {
        var current: NSView? = superview
        while let candidate = current {
            if let scrollView = candidate as? NSScrollView {
                styleHold = scrollView.observe(\.scrollerStyle, options: .initial) { scrollView, _ in
                    guard scrollView.scrollerStyle != .overlay else { return }
                    scrollView.scrollerStyle = .overlay
                }
                return
            }
            current = candidate.superview
        }
    }
}

/// Toggle row built on `GroupRow`, matching Dictionary's `Learning` card
/// (small macOS switch, `GroupRow`'s label, sub-caption and height).
struct SettingsToggleRow: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool
    var disabled: Bool = false

    var body: some View {
        GroupRow(label: L10n.text(title), sub: subtitle.map { L10n.text($0) }) {
            Toggle(L10n.text(title), isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}

/// Expandable row inside a `GroupCard` that keeps `GroupRow`'s exact
/// inset, minimum height, and typography instead of SwiftUI's misaligned
/// default `DisclosureGroup` chrome.
struct SettingsDisclosureRow<Content: View>: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let title: String
    var subtitle: String?
    private let content: Content
    @State private var isExpanded: Bool

    init(title: String, subtitle: String? = nil, expanded: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        _isExpanded = State(initialValue: expanded)
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(VeloraMotion.quick) {
                    isExpanded.toggle()
                }
            } label: {
                GroupRow(label: L10n.text(title), sub: subtitle.map { L10n.text($0) }) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))

            if isExpanded {
                GroupDivider()
                content
                    .padding(.horizontal, VeloraSpacing.cardInset)
                    .padding(.vertical, VeloraSpacing.m)
            }
        }
    }
}

/// One selectable entry in a `CapsuleOptionMenu`.
struct CapsuleMenuItem<Value: Hashable> {
    let value: Value
    let title: String
    let isSeparatorBefore: Bool
    /// A group header drawn above this item ("Ollama Cloud").
    let sectionTitle: String?

    init(_ value: Value, title: String, separatorBefore: Bool = false, sectionTitle: String? = nil) {
        self.value = value
        self.title = title
        self.isSeparatorBefore = separatorBefore
        self.sectionTitle = sectionTitle
    }
}

/// Quiet pill chooser backed directly by an AppKit `NSView` overlay that
/// opens `NSMenu.popUp(positioning:at:in:)` on `mouseDown`.
///
/// Using an AppKit `mouseDown` responder (`ShellTriggerView`, like
/// `NSPopUpButton`) avoids both SwiftUI `Menu` click drops in
/// `ScrollView`/full-screen Spaces and background `NSView` hit-test
/// interception, and opens on the very first click even when the window is
/// inactive (`acceptsFirstMouse = true`).
struct CapsuleOptionMenu<Value: Hashable>: View {
    let label: String
    let valueTitle: String
    var systemImage: String?
    let items: [CapsuleMenuItem<Value>]
    let selectedValue: Value?
    let onSelect: (Value) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isPressed = false

    private static var height: CGFloat { 28 }
    private static var chevronSize: CGFloat { 9 }
    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .circular)
    }

    init(
        _ label: String,
        value: String,
        systemImage: String? = nil,
        selection: Binding<Value>,
        items: [CapsuleMenuItem<Value>]
    ) {
        self.label = label
        self.valueTitle = value
        self.systemImage = systemImage
        self.items = items
        self.selectedValue = selection.wrappedValue
        self.onSelect = { selection.wrappedValue = $0 }
    }

    init(
        _ label: String,
        title: String,
        systemImage: String? = nil,
        items: [CapsuleMenuItem<Value>],
        selected: Value? = nil,
        onSelect: @escaping (Value) -> Void
    ) {
        self.label = label
        self.valueTitle = title
        self.systemImage = systemImage
        self.items = items
        self.selectedValue = selected
        self.onSelect = onSelect
    }

    var body: some View {
        HStack(spacing: VeloraSpacing.xs) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(valueTitle)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: Self.chevronSize, weight: .semibold))
                .foregroundStyle(VeloraPanel.ink2)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, VeloraSpacing.m)
        .frame(height: Self.height)
        // The quiet pill: the selection fill, no border (like `.capsule`).
        .background(
            Self.shape
                .fill(isPressed ? Color.primary.opacity(0.16) : VeloraPanel.selection))
        .opacity(isEnabled ? 1 : 0.4)
        .fixedSize()
        .overlay(
            CapsuleMenuTrigger(
                label: label,
                valueTitle: valueTitle,
                items: items,
                selectedValue: selectedValue,
                isEnabled: isEnabled,
                onSelect: onSelect,
                onPressedChange: { isPressed = $0 }
            )
        )
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(valueTitle)
        .accessibilityAddTraits(.isButton)
    }
}

private struct CapsuleMenuTrigger<Value: Hashable>: NSViewRepresentable {
    let label: String
    let valueTitle: String
    let items: [CapsuleMenuItem<Value>]
    let selectedValue: Value?
    let isEnabled: Bool
    let onSelect: (Value) -> Void
    let onPressedChange: (Bool) -> Void

    func makeNSView(context: Context) -> CapsuleMenuTriggerNSView<Value> {
        let view = CapsuleMenuTriggerNSView<Value>()
        update(view)
        return view
    }

    func updateNSView(_ nsView: CapsuleMenuTriggerNSView<Value>, context: Context) {
        update(nsView)
    }

    private func update(_ view: CapsuleMenuTriggerNSView<Value>) {
        view.menuLabel = label
        view.valueTitle = valueTitle
        view.items = items
        view.selectedValue = selectedValue
        view.isMenuEnabled = isEnabled
        view.onSelect = onSelect
        view.onPressedChange = onPressedChange
    }
}

final class CapsuleMenuTriggerNSView<Value: Hashable>: ShellTriggerView {
    /// The AppKit call that shows the menu; a test swaps it.
    var present: (CapsuleMenuTriggerNSView<Value>, NSMenu) -> Void = { view, menu in
        view.bringForward()
        _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }
    var menuLabel: String = ""
    var valueTitle: String = ""
    var items: [CapsuleMenuItem<Value>] = []
    var selectedValue: Value?
    var isMenuEnabled: Bool = true
    var onSelect: (Value) -> Void = { _ in }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isMenuEnabled else { return nil }
        return super.hitTest(point)
    }

    override func trigger() {
        guard isMenuEnabled, !items.isEmpty else { return }
        presentMenu()
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .popUpButton
    }

    override func accessibilityLabel() -> String? {
        menuLabel
    }

    override func accessibilityValue() -> Any? {
        valueTitle
    }

    override func accessibilityPerformPress() -> Bool {
        guard isMenuEnabled, !items.isEmpty else { return false }
        presentMenu()
        return true
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu(title: menuLabel)
        menu.autoenablesItems = false
        for (index, item) in items.enumerated() {
            if item.isSeparatorBefore && index > 0 {
                menu.addItem(.separator())
            }
            if let sectionTitle = item.sectionTitle {
                menu.addItem(.sectionHeader(title: sectionTitle))
            }
            let menuItem = NSMenuItem(
                title: item.title,
                action: #selector(picked(_:)),
                keyEquivalent: "")
            menuItem.target = self
            menuItem.tag = index
            menuItem.isEnabled = true
            if let selectedValue, item.value == selectedValue {
                menuItem.state = .on
            }
            menu.addItem(menuItem)
        }
        return menu
    }

    func presentMenu() {
        onPressedChange(true)
        defer { onPressedChange(false) }
        present(self, buildMenu())
    }

    @objc private func picked(_ sender: NSMenuItem) {
        let index = sender.tag
        guard items.indices.contains(index) else { return }
        onSelect(items[index].value)
    }
}
