import AppKit
import SwiftUI

// Shared visual language for the settings window. Everything renders with
// solid colors — the offscreen snapshot renderer composites materials as
// blank surfaces — and every pane sits on the one canvas/card pair below
// (grouped Forms hide their own scroll background to reveal it), so the
// whole window reads as a single surface in both themes.

/// The settings window's canonical surfaces. Canvas is the window and pane
/// ground, card the elevated surface on top of it, raised one step further
/// (a sunk well on light). Defined as explicit sRGB values because no
/// public semantic NSColor gives one consistent answer across Forms,
/// ScrollViews, and the titlebar. Brand v2: warm ink on dark, warm paper
/// on light.
enum VeloraPanel {
    /// Picks `dark` under `.darkAqua`, `light` otherwise.
    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    private static func srgb(_ r: Int, _ g: Int, _ b: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: alpha)
    }

    /// Ink (#161311 window) / paper (#faf8f5 window).
    static let canvasColor = dynamic(dark: srgb(22, 19, 17), light: srgb(250, 248, 245))
    /// Ink card (#201d1b) / paper card (#ffffff).
    static let cardColor = dynamic(dark: srgb(32, 29, 27), light: .white)
    /// Ink raised (#2c2927) / paper sunk (#f3f1ee): wells, code, inset fields.
    static let raisedColor = dynamic(dark: srgb(44, 41, 39), light: srgb(243, 241, 238))

    /// Sidebar fill: opaque obsidian (#1b1816) on dark, darker than a card
    /// and a step up from the canvas; white 62 % glass on light. Always drawn
    /// under the material so the sidebar survives the snapshot pipeline.
    static let sidebarColor = dynamic(
        dark: srgb(27, 24, 22),
        light: NSColor.white.withAlphaComponent(0.62))
    /// Sidebar border, white 9 % / white 90 %.
    static let sidebarLineColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.09),
        light: NSColor.white.withAlphaComponent(0.90))
    /// Sidebar inner top highlight, white 7 % / white 90 %.
    static let sidebarHighlightColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.07),
        light: NSColor.white.withAlphaComponent(0.90))
    /// Selected sidebar row, hover and quiet button fill: white 12 % on dark /
    /// ink 8.5 % on light.
    static let sidebarSelectionColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.12),
        light: srgb(29, 26, 24, alpha: 0.085))
    /// Hairline for card borders and dividers, white 9 % / ink 11 %.
    static let hairlineColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.09),
        light: srgb(29, 26, 24, alpha: 0.11))
    /// A card's paper shadow: ink 4.5 % on light, none on dark.
    static let cardShadowColor = dynamic(
        dark: .clear, light: srgb(29, 26, 24, alpha: 0.045))
    /// A card's top inner sheen: white 5 % on dark, none on light.
    static let cardSheenColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.05), light: .clear)
    /// The stronger hairline: field borders, dashed "add" outlines. 18 %.
    static let hairlineStrongColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.18),
        light: srgb(29, 26, 24, alpha: 0.18))
    /// Secondary ink (#c2bbb5 / #56514d): card headers, sub-captions.
    static let ink2Color = dynamic(dark: srgb(194, 187, 181), light: srgb(86, 81, 77))
    /// Muted ink (#9c958f / #716b66): hints, placeholders.
    static let ink3Color = dynamic(dark: srgb(156, 149, 143), light: srgb(113, 107, 102))
    /// Accent wash, sky 14 % on dark / sky-deep 10 % on light: selected rows
    /// and cards, accent tags.
    static let accentSoftColor = dynamic(
        dark: srgb(77, 172, 246, alpha: 0.14),
        light: srgb(15, 116, 197, alpha: 0.10))
    /// Warm tag text (#e78a45 / #b3591d) and its wash.
    static let warmInkColor = dynamic(dark: srgb(231, 138, 69), light: srgb(179, 89, 29))
    static let warmSoftColor = dynamic(
        dark: srgb(231, 138, 69, alpha: 0.14),
        light: srgb(192, 99, 37, alpha: 0.10))
    /// Text on an accent-filled control: ink on dark (sky is light), white
    /// on light (sky-deep is dark).
    static let onAccentColor = dynamic(dark: srgb(22, 19, 17), light: .white)
    /// Grouped section fill, black 2.5 % on light / white 4 % on dark: the
    /// fill a grouped `Form` draws under its sections (measured on paper and
    /// ink), so `GroupCard` outside a Form looks like the Form's cards.
    static let groupFillColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.04),
        light: NSColor.black.withAlphaComponent(0.025))

    static let canvas = Color(nsColor: canvasColor)
    static let card = Color(nsColor: cardColor)
    static let raised = Color(nsColor: raisedColor)
    static let sidebar = Color(nsColor: sidebarColor)
    static let sidebarLine = Color(nsColor: sidebarLineColor)
    static let sidebarHighlight = Color(nsColor: sidebarHighlightColor)
    static let sidebarSelection = Color(nsColor: sidebarSelectionColor)
    static let hairline = Color(nsColor: hairlineColor)
    static let hairlineStrong = Color(nsColor: hairlineStrongColor)
    /// Hover, quiet buttons and keycaps share the sidebar's selection fill.
    static let selection = Color(nsColor: sidebarSelectionColor)
    static let ink2 = Color(nsColor: ink2Color)
    static let ink3 = Color(nsColor: ink3Color)
    static let accentSoft = Color(nsColor: accentSoftColor)
    static let warmInk = Color(nsColor: warmInkColor)
    static let warmSoft = Color(nsColor: warmSoftColor)
    static let onAccent = Color(nsColor: onAccentColor)
    static let groupFill = Color(nsColor: groupFillColor)
}

/// Corner radii. Nested surfaces stay concentric (outer = inner + padding).
enum VeloraRadius {
    static let control: CGFloat = 6   // keycaps, chips, small buttons
    static let tile: CGFloat = 8      // icon tiles, thumbnails, rows
    static let row: CGFloat = 9       // sidebar rows
    static let card: CGFloat = 12     // cards and sheets
    static let sidebar: CGFloat = 14  // the floating glass sidebar
    static let capsule: CGFloat = 14  // 28 pt capsule buttons
    static let window: CGFloat = 18   // cosmetic only; AppKit owns the corners
}

/// Coloured icon tile with a white symbol: 22 pt in the sidebar (radius 6),
/// 26 pt in the Modes rail (radius 7), 34 pt in a mode's header (radius 9).
struct IconTile: View {
    let symbol: String
    let color: Color
    var side: CGFloat = 26

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: (side * 0.55).rounded(), weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(
                RoundedRectangle(cornerRadius: (side * 0.27).rounded(), style: .continuous)
                    .fill(color))
            .accessibilityHidden(true)
    }
}

/// The tile colours of the sidebar panes and the built-in modes. A custom
/// mode takes `custom`.
enum VeloraTileColor {
    private static func hex(_ value: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }

    static let modes = hex(0x0F74C5)
    static let history = hex(0x8E4EC6)
    static let dictionary = hex(0x30A46C)
    static let meetings = hex(0xE5484D)
    static let settings = hex(0x6F6E77)

    static let custom = hex(0x0B6E8A)

    /// A built-in mode's colour by its name, `custom` for anything else.
    static func mode(named name: String) -> Color {
        switch name.lowercased() {
        case "default": return hex(0x0F74C5)
        case "agent": return hex(0x7C3AED)
        case "code": return hex(0x16A34A)
        case "email": return hex(0xD97706)
        case "message": return hex(0xE5484D)
        case "note": return hex(0x0B6E8A)
        case "raw": return hex(0x6F6E77)
        // Zinc 800 disappears on the ink canvas; dark takes zinc 600.
        case "terminal":
            return Color(nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(srgbRed: 82 / 255, green: 82 / 255, blue: 91 / 255, alpha: 1)
                    : NSColor(srgbRed: 39 / 255, green: 39 / 255, blue: 42 / 255, alpha: 1)
            })
        default: return custom
        }
    }
}

/// A small key hint ("⌘1"). `.boxed` is 11 pt semibold on the selection
/// fill with a hairline border, 20 pt tall; `.ghost` is the same text with
/// no box, in the quietest ink, for a sidebar or rail row whose tile and
/// title should own the row.
struct Kbd: View {
    enum Style {
        case boxed
        case ghost
    }

    let text: String
    var style = Style.boxed

    init(_ text: String, style: Style = .boxed) {
        self.text = text
        self.style = style
    }

    var body: some View {
        switch style {
        case .boxed:
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeloraPanel.ink2)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 5)
                .frame(minWidth: 20, minHeight: 20, maxHeight: 20)
                .background(
                    RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                        .fill(VeloraPanel.selection))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                        .strokeBorder(VeloraPanel.hairline, lineWidth: 1))
                .accessibilityHidden(true)
        case .ghost:
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(VeloraPanel.ink3)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }
}

/// The calm badge on a list row: a mode, a source, a state. It draws the
/// text in the case it is given (Title Case, never capitals), 11 pt medium,
/// on a soft fill of `tint` with the text in a readable shade of it. Without
/// a tint it is neutral: quiet fill, secondary ink.
///
///     VeloraBadge("Email", tint: VeloraTileColor.mode(named: "Email"))
///     VeloraBadge("Slack Huddle")
struct VeloraBadge: View {
    let text: String
    var tint: Color?

    @Environment(\.self) private var environment
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: String, tint: Color? = nil) {
        self.text = text
        self.tint = tint
    }

    private var isDark: Bool { colorScheme == .dark }

    /// The tint pulled toward white on dark and toward ink on light, so a
    /// pale or a near-black tile colour both stay readable as text.
    private var ink: Color {
        guard let tint else { return VeloraPanel.ink2 }
        let base = tint.resolve(in: environment)
        let target: Float = isDark ? 1 : 0.1
        let amount: Float = isDark ? 0.5 : 0.25
        func mix(_ channel: Float) -> Double {
            Double(channel + (target - channel) * amount)
        }
        return Color(.sRGB, red: mix(base.red), green: mix(base.green), blue: mix(base.blue))
    }

    private var fill: Color {
        guard let tint else { return VeloraPanel.selection }
        return tint.opacity(isDark ? 0.22 : 0.11)
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(ink)
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(fill))
    }
}

/// A small capital tag for a header: accent ("BUILT-IN") or warm (a mode's
/// kind, "EMAIL"). 18 pt tall, 10.5 pt bold. A list row takes a
/// `VeloraBadge` instead.
struct VeloraTag: View {
    enum Tone {
        case accent
        case warm
    }

    let text: String
    var tone = Tone.accent

    init(_ text: String, tone: Tone = .accent) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .bold))
            .tracking(0.3)
            .textCase(.uppercase)
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(tone == .accent ? VeloraBrand.accent : VeloraPanel.warmInk)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tone == .accent ? VeloraPanel.accentSoft : VeloraPanel.warmSoft))
    }
}

/// The app's segmented control: a raised track with a hairline border, the
/// selected segment a `card` pill with a soft shadow. Use it wherever a
/// segmented `Picker` was (a native one cannot take the track and greys its
/// selection in an inactive window).
///
///     ╭─────────────────────────╮
///     │  Off  ┃ Light ┃  Full   │   24 pt segments in a 28 pt track
///     ╰─────────────────────────╯
///
///     VeloraSegmented("Cleanup", selection: $level, options: [
///         (.off, "Off"), (.light, "Light"), (.full, "Full"),
///     ])
struct VeloraSegmented<Value: Hashable>: View {
    typealias Option = (value: Value, title: String)

    private let label: String
    @Binding private var selection: Value
    private let options: [Option]

    @Environment(\.isEnabled) private var isEnabled

    /// `label` names the control for VoiceOver; it is not drawn.
    init(_ label: String, selection: Binding<Value>, options: [Option]) {
        self.label = label
        self._selection = selection
        self.options = options
    }

    private static var segmentShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                segment(option)
            }
        }
        .padding(2)
        .veloraWell(radius: 9)
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.45)
        .focusable()
        .onMoveCommand { direction in
            switch direction {
            case .left: step(-1)
            case .right: step(1)
            default: break
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func segment(_ option: Option) -> some View {
        let selected = option.value == selection
        return Button {
            selection = option.value
        } label: {
            Text(option.title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(VeloraPanel.ink2))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background {
                    if selected {
                        Self.segmentShape
                            .fill(VeloraPanel.card)
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                    }
                }
                .contentShape(Self.segmentShape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func step(_ delta: Int) {
        guard let index = options.firstIndex(where: { $0.value == selection }) else {
            return
        }
        let next = index + delta
        if options.indices.contains(next) {
            selection = options[next].value
        }
    }
}

extension View {
    /// The raised well a field, an editor, a chip or a preview box sits in on
    /// a card: `raised` fill with a hairline border.
    func veloraWell(radius: CGFloat = VeloraRadius.tile) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(VeloraPanel.raised))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(VeloraPanel.hairline, lineWidth: 1))
    }

    /// The card surface, radius 12: `card` fill and a hairline border, with
    /// a soft paper shadow on light and a faint top sheen on dark.
    func veloraCard(radius: CGFloat = VeloraRadius.card) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(VeloraPanel.card)
                .shadow(color: Color(nsColor: VeloraPanel.cardShadowColor), radius: 6, x: 0, y: 2))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(VeloraPanel.hairline, lineWidth: 1))
        .overlay(
            RoundedRectangle(cornerRadius: max(radius - 1, 0), style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color(nsColor: VeloraPanel.cardSheenColor), .clear],
                        startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35)),
                    lineWidth: 0.5)
                .padding(1)
                .allowsHitTesting(false))
    }
}

/// How a `StatTile` colours its value.
enum StatEmphasis {
    case plain
    /// Tints the value with `VeloraBrand.accent` (the pane's one hero number).
    case accent
}

/// A keyboard shortcut drawn as physical keycaps: one cap per modifier
/// symbol, one for the key ("⌃⇧A" → [⌃][⇧][A]). Bare-modifier shortcuts
/// ("Right ⌥") render as a single wider cap.
struct KeycapsLabel: View {
    let hotkey: Hotkey

    private var caps: [String] {
        let label = hotkey.displayLabel
        if hotkey.isModifierOnly { return [label] }
        var symbols: [String] = []
        var rest = label[...]
        while let first = rest.first, "⌃⌥⇧⌘".contains(first) {
            symbols.append(String(first))
            rest = rest.dropFirst()
        }
        let key = String(rest)
        return key.isEmpty ? symbols : symbols + [key]
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                Text(cap)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, cap.count > 1 ? 8 : 0)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(
                        RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                            .fill(VeloraPanel.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                            .strokeBorder(VeloraPanel.hairline, lineWidth: 1))
            }
        }
        // Primary even as a Form row's value, which LabeledContent greys:
        // the same shortcut reads the same in Settings, Home and onboarding.
        .foregroundStyle(.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hotkey.displayName)
    }
}

/// Hairline divider tuned for card interiors.
struct CardDivider: View {
    var body: some View {
        Rectangle()
            .fill(VeloraPanel.hairline)
            .frame(height: 1)
    }
}

// MARK: - Brand v2 window chrome

/// Sidebar and detail geometry shared by the main and Settings windows.
/// One row height, one symbol well, one rail inset, one top clearance, one
/// selection fill — MainSidebar and SettingsSidebar cannot drift. Title
/// baseline is `detailTop` + a `PaneHeader` (`titleHeight`); both shells
/// wrap their detail column in `WindowShell` so those numbers live once.
enum WindowShellMetrics {
    /// Sidebar width including its rail inset on each side.
    static let sidebarWidth: CGFloat = 200
    /// Room left at the top of the glass sidebar for the traffic lights,
    /// which sit inside it under `.fullSizeContentView`.
    static let trafficLightClearance: CGFloat = 52
    /// Gap between the sidebar's outer edge and the detail column.
    static let sidebarGap: CGFloat = 16
    /// Puts the `PaneHeader` centre (8 + 36 / 2 = 26) level with the
    /// traffic lights under the shell's unified toolbar.
    static let detailTop: CGFloat = 8
    static let detailTrailing: CGFloat = 24
    static let detailBottom: CGFloat = 22
    static let detailLeading: CGFloat = 20
    /// Finder/Notes-style rail row (MainSidebar and SettingsSidebar).
    static let rowHeight: CGFloat = 32
    /// Gap between rail rows.
    static let rowSpacing: CGFloat = 2
    /// 22 pt well for the monochrome symbol and the coloured IconTile.
    static let symbolWell: CGFloat = 22
    /// SF Symbol point size inside the monochrome well.
    static let symbolSize: CGFloat = 16
    /// Inset inside and around the glass rail.
    static let railInset: CGFloat = VeloraSpacing.s
    /// `PaneHeader` height — both shells place this under `detailTop`.
    static let titleHeight: CGFloat = 36
    /// Room above the first rail row: clearance minus the outer and inner
    /// insets `FloatingSidebar` already applies.
    ///
    ///     window top
    ///       ├ outer railInset
    ///       ├ inner railInset
    ///       ├ sidebarTopClearance  ← this
    ///       └ first row
    static var sidebarTopClearance: CGFloat {
        trafficLightClearance - 2 * railInset
    }

    /// Detail column leading: form inset + gap, minus the rail's outer inset.
    static var detailColumnLeading: CGFloat {
        detailLeading + sidebarGap - railInset
    }
}

/// The one chrome both shell windows compose: glass sidebar on the left,
/// padded detail column on the right, on the plain canvas. Callers put a
/// `PaneHeader` at the top of `detail` so the title baseline is identical
/// by construction, not by copying padding numbers.
struct WindowShell<Sidebar: View, Detail: View>: View {
    private let sidebar: Sidebar
    private let detail: Detail

    init(
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder detail: () -> Detail
    ) {
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: WindowShellMetrics.sidebarWidth)
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, WindowShellMetrics.detailTop)
                .padding(.trailing, WindowShellMetrics.detailTrailing)
                .padding(.bottom, WindowShellMetrics.detailBottom)
                .padding(.leading, WindowShellMetrics.detailColumnLeading)
        }
        .background(VeloraPanel.canvas)
        .tint(VeloraBrand.accent)
        .ignoresSafeArea()
    }
}

/// Empty band at the top of a glass rail so the first row clears the
/// traffic lights sitting inside `.fullSizeContentView`.
struct SidebarTopSpace: View {
    var body: some View {
        Color.clear.frame(height: WindowShellMetrics.sidebarTopClearance)
    }
}

/// Shared row chrome: one height, one horizontal inset, one selection fill.
/// Main rows drop a monochrome symbol into this; Settings rows drop a
/// coloured `IconTile` — the one deliberate difference.
struct SidebarRowFrame<Content: View>: View {
    let selected: Bool
    private let focus: SidebarFocus
    private let content: Content

    init(
        selected: Bool, focus: SidebarFocus = .inactive,
        @ViewBuilder content: () -> Content
    ) {
        self.selected = selected
        self.focus = focus
        self.content = content()
    }

    /// Accent on the selected row while the list has keyboard focus, grey
    /// otherwise.
    private var fill: Color {
        guard selected else {
            return .clear
        }

        return focus == .focused ? VeloraBrand.accent : VeloraPanel.sidebarSelection
    }

    var body: some View {
        content
            .padding(.horizontal, WindowShellMetrics.railInset)
            .frame(height: WindowShellMetrics.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous)
                    .fill(fill))
            .contentShape(
                RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous))
    }
}

/// The window's ambient glow: a sky radial at the top-left and an apricot
/// radial at the bottom-right, placed behind all window content. The
/// opacities differ per theme (sky 22 % dark / 18 % light, apricot 16 % /
/// 14 %): ink swallows a tint that paper shows, so dark runs stronger.
///
///     ┌────────────────────────┐
///     │ ◜ sky                  │
///     │                        │
///     │                apricot ◞│
///     └────────────────────────┘
struct WindowGlow: View {
    @Environment(\.colorScheme) private var colorScheme

    private static let skyOpacityDark = 0.22
    private static let skyOpacityLight = 0.18
    private static let apricotOpacityDark = 0.16
    private static let apricotOpacityLight = 0.14
    /// Radius as a fraction of the window's longer side.
    private static let reach = 0.65

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        GeometryReader { geometry in
            let radius = max(geometry.size.width, geometry.size.height) * Self.reach
            ZStack {
                RadialGradient(
                    colors: [
                        VeloraBrand.sky.color.opacity(
                            isDark ? Self.skyOpacityDark : Self.skyOpacityLight),
                        .clear,
                    ],
                    center: .topLeading, startRadius: 0, endRadius: radius)
                RadialGradient(
                    colors: [
                        VeloraBrand.apricot.color.opacity(
                            isDark ? Self.apricotOpacityDark : Self.apricotOpacityLight),
                        .clear,
                    ],
                    center: .bottomTrailing, startRadius: 0, endRadius: radius)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The floating glass sidebar: inset 8 pt on every side, radius 14, a
/// translucent fill under the material (materials render blank offscreen,
/// see docs/DESIGN.md §3), hairline border, inner top highlight and a soft
/// shadow. The caller fills it with `SidebarRow`s.
///
///     ┌ window ──────────────────────┐
///     │ ┌ 8 pt ┐                     │
///     │ │ ▒▒▒▒ │  ← glass, radius 14 │
///     │ │ ▒row▒ │                    │
///     │ │ ▒▒▒▒ │                     │
///     │ └──────┘                     │
///     └──────────────────────────────┘
struct FloatingSidebar<Content: View>: View {
    private let content: Content

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.sidebar, style: .continuous)
    }

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WindowShellMetrics.rowSpacing) {
            content
        }
        .padding(WindowShellMetrics.railInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Self.shape.fill(VeloraPanel.sidebar))
        .modifier(SidebarGlass())
        .overlay(Self.shape.strokeBorder(VeloraPanel.sidebarLine, lineWidth: 1))
        .overlay(
            // Inner top highlight: a 1 pt stroke that fades out by mid-height.
            Self.shape.strokeBorder(
                LinearGradient(
                    colors: [VeloraPanel.sidebarHighlight, .clear],
                    startPoint: .top, endPoint: .center),
                lineWidth: 1)
            .padding(1))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(WindowShellMetrics.railInset)
    }
}

/// Liquid glass behind the sidebar on macOS 26; a no-op on earlier systems,
/// where the translucent fill alone carries the look.
private struct SidebarGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(
                .regular,
                in: RoundedRectangle(cornerRadius: VeloraRadius.sidebar, style: .continuous))
        } else {
            content
        }
    }
}

/// One sidebar entry: a 22 pt coloured `IconTile` when `tint` is set (a
/// monochrome SF Symbol otherwise) and a 13 pt title on a 32 pt row.
/// `trailing` is for a hint such as the "⌘1" `Kbd`.
///
///     ┌──────────────────────────┐ 32 pt, radius 9
///     │ ▣  Modes            ⌘1   │
///     └──────────────────────────┘
struct SidebarRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let selected: Bool
    var focus = SidebarFocus.inactive
    var tint: Color?
    @ViewBuilder var trailing: Trailing

    /// The selected row on the accent fill reads in on-accent ink.
    private var onAccentFill: Bool {
        selected && focus == .focused
    }

    private var symbolStyle: AnyShapeStyle {
        if onAccentFill {
            return AnyShapeStyle(VeloraPanel.onAccent)
        }

        return selected ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.secondary)
    }

    var body: some View {
        SidebarRowFrame(selected: selected, focus: focus) {
            HStack(spacing: VeloraSpacing.s) {
                if let tint {
                    IconTile(symbol: symbol, color: tint, side: WindowShellMetrics.symbolWell)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: WindowShellMetrics.symbolSize, weight: .medium))
                        .foregroundStyle(symbolStyle)
                        .frame(
                            width: WindowShellMetrics.symbolWell,
                            height: WindowShellMetrics.symbolWell)
                        .accessibilityHidden(true)
                }
                // The label colour by appearance, like the fill under it.
                // `.primary` here follows the glass's own reading of its
                // backdrop, which drew dark titles on the dark sidebar.
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(
                        onAccentFill
                            ? AnyShapeStyle(VeloraPanel.onAccent)
                            : AnyShapeStyle(Color(nsColor: .labelColor)))
                    .lineLimit(1)
                Spacer(minLength: 0)
                trailing
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

extension SidebarRow where Trailing == EmptyView {
    init(
        symbol: String, title: String, selected: Bool, focus: SidebarFocus = .inactive,
        tint: Color? = nil
    ) {
        self.init(symbol: symbol, title: title, selected: selected, focus: focus, tint: tint) {
            EmptyView()
        }
    }
}

/// Whether a sidebar list has keyboard focus. As in Finder, the selected
/// row turns accent while its list has focus and stays grey otherwise; a
/// focus ring around the whole list is never drawn.
enum SidebarFocus {
    case inactive
    case focused

    /// Focused only while the list holds focus in the key window: the
    /// selection turns grey when the window is inactive, even though the
    /// list keeps its focus for when the window comes back.
    init(listFocused: Bool, window: ControlActiveState) {
        self = listFocused && window == .key ? .focused : .inactive
    }
}

/// A pane's title: 24 pt regular serif (New York) with tightened tracking.
/// `size` is 22 for the Modes rail.
struct PaneTitle: View {
    let title: String
    var size: CGFloat = 24

    var body: some View {
        Text(title)
            .font(VeloraFont.serif(size))
            .tracking(-0.25)
            .lineLimit(1)
    }
}

/// The editorial serif (the system serif, New York) every heading uses.
enum VeloraFont {
    static func serif(_ size: CGFloat) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }
}

/// Pane header: title on the left, controls on the right, 36 pt tall.
///
///     Dictation                        [ Reset ] [ Test ]   36 pt
struct PaneHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            PaneTitle(title: title)
            Spacer(minLength: VeloraSpacing.m)
            trailing
        }
        .frame(height: WindowShellMetrics.titleHeight)
    }
}

extension PaneHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// A serif headline (the system serif, New York, via `design: .serif`)
/// whose closing full stop is drawn in the warm accent. Pass the sentence
/// WITHOUT its full stop; the view appends it.
///
///     Say it once. It's already typed●   ← ● is apricot
struct SerifHeadline: View {
    enum Size {
        case standard
        case hero

        var points: CGFloat {
            switch self {
            case .standard: return 30
            case .hero: return 34
            }
        }
    }

    let text: String
    var size: Size = .standard

    init(_ text: String, size: Size = .standard) {
        self.text = text
        self.size = size
    }

    var body: some View {
        (Text(text) + Text(".").foregroundStyle(VeloraBrand.warm))
            .font(.system(size: size.points, weight: .regular, design: .serif))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The app's card: `card` fill with a 1 pt hairline border, radius 12. The
/// optional header sits inside the card's top edge in small capitals, with
/// an optional link or hint on its trailing edge; rows are `GroupRow`s
/// separated by `GroupDivider`s; an optional footer sits below the card.
///
///     ┌───────────────────────────┐
///     │ SECTION              hint │  11.5 pt semibold caps · 12 pt hint
///     │ Label            [toggle] │  GroupRow
///     │───────────────────────────│  GroupDivider
///     │ Label            [popup]  │
///     └───────────────────────────┘
///     Footer note.                  caption secondary (SettingsFooter)
struct GroupCard<Content: View>: View {
    /// A link on the header's trailing edge ("Open History").
    typealias HeaderLink = (title: String, action: () -> Void)

    private let header: String?
    private let headerLink: HeaderLink?
    /// VoiceOver's name and state for the link, when its on-screen title
    /// alone doesn't say what it acts on ("Show" → "Show Transcript").
    private let headerLinkAccessibility: (label: String, value: String)?
    /// Secondary text on the header's trailing edge, in place of a link
    /// ("Best day 15 Sep · 3,000 words" over a Stats chart).
    private let headerCaption: String?
    private let footer: String?
    private let content: Content

    private static var labelInset: CGFloat { 14 }

    init(
        header: String? = nil, headerLink: HeaderLink? = nil,
        headerLinkAccessibility: (label: String, value: String)? = nil,
        headerCaption: String? = nil, footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.header = header
        self.headerLink = headerLink
        self.headerLinkAccessibility = headerLinkAccessibility
        self.headerCaption = headerCaption
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            VStack(alignment: .leading, spacing: 0) {
                if let header {
                    CardHeaderBar(header) {
                        if let headerLink {
                            Button(headerLink.title, action: headerLink.action)
                                .buttonStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(VeloraBrand.accent)
                                .modifier(HeaderLinkAccessibility(named: headerLinkAccessibility))
                        }
                        if let headerCaption {
                            CardHeaderCaption(headerCaption)
                        }
                    }
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .veloraCard()
            if let footer {
                SettingsFooter(footer)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Self.labelInset)
            }
        }
    }
}

/// A card's header zone: the capital label, an optional trailing hint or
/// control, then a hairline. 13 pt above, 9 pt below, 14 pt at the sides.
/// `GroupCard` draws it; a card built by hand uses it so every header in the
/// app keeps one rhythm.
///
///     CardHeaderBar("Instructions", caption: "466 characters")
struct CardHeaderBar<Trailing: View>: View {
    private let title: String
    private let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                CardHeaderLabel(title)
                Spacer(minLength: VeloraSpacing.s)
                trailing
            }
            .padding(.top, 13)
            .padding(.horizontal, 14)
            .padding(.bottom, 9)
            Rectangle()
                .fill(VeloraPanel.hairline)
                .frame(height: 0.5)
        }
    }
}

extension CardHeaderBar where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

extension CardHeaderBar where Trailing == CardHeaderCaption {
    init(_ title: String, caption: String) {
        self.init(title) { CardHeaderCaption(caption) }
    }
}

/// The quiet hint on a card header's trailing edge: 12 pt in the quietest ink.
struct CardHeaderCaption: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink3)
            .monospacedDigit()
            .lineLimit(1)
    }
}

/// A card's header label: 11.5 pt semibold capitals in secondary ink. The
/// string stays in its own case for VoiceOver and search.
struct CardHeaderLabel: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .tracking(0.4)
            .textCase(.uppercase)
            .foregroundStyle(VeloraPanel.ink2)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Applies a header link's VoiceOver name and state when it has them, and
/// leaves the default (its title, no value) untouched otherwise.
private struct HeaderLinkAccessibility: ViewModifier {
    let named: (label: String, value: String)?

    func body(content: Content) -> some View {
        if let named {
            content
                .accessibilityLabel(named.label)
                .accessibilityValue(named.value)
        } else {
            content
        }
    }
}

/// Hairline between two `GroupRow`s, across the card's full width.
struct GroupDivider: View {
    var body: some View {
        CardDivider()
    }
}

/// One row of a `GroupCard`: 13 pt medium label with an optional 12 pt
/// secondary sub-caption, and a trailing control. At least 44 pt tall.
struct GroupRow<Trailing: View>: View {
    let label: String
    var sub: String?
    @ViewBuilder var trailing: Trailing

    private static var minHeight: CGFloat { 44 }
    private static var inset: CGFloat { 14 }

    var body: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                if let sub {
                    Text(sub)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, VeloraSpacing.s)
        .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .leading)
    }
}

extension GroupRow where Trailing == EmptyView {
    init(label: String, sub: String? = nil) {
        self.init(label: label, sub: sub) { EmptyView() }
    }
}

/// 28 pt quiet capsule on the selection fill (darker when pressed), 12 pt
/// label. Dims when disabled, like `PrimaryCapsuleButtonStyle` (Modes'
/// Delete is disabled on a built-in mode).
struct CapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    private static var height: CGFloat { 28 }
    private static var pressedOpacity: Double { 0.16 }
    private static var disabledOpacity: Double { 0.4 }

    /// Circular, not continuous. At a radius of half the height, the
    /// continuous shape (and Capsule) strokes a straight edge that stands
    /// 1 pt off each end, which read as a stray native bezel on every
    /// capsule and HeaderMenu. The circular one rounds cleanly into the
    /// same stadium.
    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .circular)
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, VeloraSpacing.m)
            .frame(height: Self.height)
            .background(
                Self.shape
                    .fill(configuration.isPressed
                        ? Color.primary.opacity(Self.pressedOpacity) : VeloraPanel.selection))
            .opacity(isEnabled ? 1 : Self.disabledOpacity)
            .contentShape(Self.shape)
    }
}

/// 28 pt primary capsule: accent fill (sky on dark, sky-deep on light) with
/// ink / white text, 12 pt semibold. Dims when disabled, since a custom
/// style gets no disabled look for free (onboarding's Continue waits on a
/// permission grant).
struct PrimaryCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    private static var height: CGFloat { 28 }
    private static var pressedOpacity: Double { 0.85 }
    private static var disabledOpacity: Double { 0.4 }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(VeloraPanel.onAccent)
            .padding(.horizontal, VeloraSpacing.m)
            .frame(height: Self.height)
            .background(
                RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .continuous)
                    .fill(VeloraBrand.accent)
                    .opacity(configuration.isPressed ? Self.pressedOpacity : 1))
            .opacity(isEnabled ? 1 : Self.disabledOpacity)
            .contentShape(RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .continuous))
    }
}

extension ButtonStyle where Self == CapsuleButtonStyle {
    /// `.buttonStyle(.capsule)`
    static var capsule: CapsuleButtonStyle { CapsuleButtonStyle() }
}

extension ButtonStyle where Self == PrimaryCapsuleButtonStyle {
    /// `.buttonStyle(.primaryCapsule)`
    static var primaryCapsule: PrimaryCapsuleButtonStyle { PrimaryCapsuleButtonStyle() }
}

/// Every pane-header menu, on the 28 pt glass capsule. A chooser shows its
/// current value and a trailing chevron, like a pop-up button, and checks
/// the current row; an actions menu is an ellipsis. One look for Home's
/// microphone, History's app filter, and the Dictionary and Meetings menus.
///
///     [🎤 MacBook Mic ⌄]   chooser: rows are a Picker, current one checked
///     [ ⋯ ]                actions: rows are Buttons
///
///     HeaderMenu("Microphone", value: name, systemImage: "mic",
///                selection: $model.inputDeviceUID) {
///         Text("System Default").tag(String?.none)
///         ForEach(devices, id: \.uid) { Text($0.name).tag(Optional($0.uid)) }
///     }
///     HeaderMenu(actions: "Meeting actions") {
///         Button("Export…") { … }
///     }
struct HeaderMenu<Content: View>: View {
    private enum Kind {
        case chooser(value: String, systemImage: String?)
        case actions
    }

    private static var chevronSize: CGFloat { 9 }

    private let label: String
    private let kind: Kind
    private let content: Content

    /// An actions menu: an ellipsis capsule. `label` names it for VoiceOver
    /// and the tooltip.
    init(actions label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.kind = .actions
        self.content = content()
    }

    var body: some View {
        Menu {
            content
        } label: {
            menuLabel
        }
        .menuStyle(.button)
        .buttonStyle(.capsule)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder private var menuLabel: some View {
        switch kind {
        case let .chooser(value, systemImage):
            HStack(spacing: VeloraSpacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(value)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: Self.chevronSize, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        case .actions:
            Image(systemName: "ellipsis.circle")
        }
    }

    private var accessibilityValue: String {
        guard case let .chooser(value, _) = kind else {
            return ""
        }

        return value
    }
}

/// A chooser's rows: an inline Picker, so the menu lists the options as
/// items and checks the selected one.
struct HeaderMenuChoices<Value: Hashable, Options: View>: View {
    let label: String
    let selection: Binding<Value>
    let options: Options

    var body: some View {
        Picker(label, selection: selection) {
            options
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

extension HeaderMenu {
    /// A chooser: shows `value` (the current option's name) and a chevron;
    /// its rows are `options`, each tagged with its `Value`.
    init<Value: Hashable, Options: View>(
        _ label: String,
        value: String,
        systemImage: String? = nil,
        selection: Binding<Value>,
        @ViewBuilder options: () -> Options
    ) where Content == HeaderMenuChoices<Value, Options> {
        self.label = label
        self.kind = .chooser(value: value, systemImage: systemImage)
        self.content = HeaderMenuChoices(label: label, selection: selection, options: options())
    }
}
