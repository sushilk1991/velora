import AppKit
import SwiftUI

// Shared visual language for the app's windows: calibrated translucent tints
// over live glass (VeloraGlass.swift). Depth comes from fill, rim and
// shadow; lines are the last resort.

/// The canonical surfaces. Canvas is the window ground, a card a sheet of
/// glass on top of it, raised a shallow well inside a card, key a raised
/// control inside a well. Everything above the canvas is translucent, so one
/// value works on any ground. Brand v2: warm ink on dark, warm paper on
/// light.
enum VeloraPanel {
    /// Picks `dark` under `.darkAqua`, `light` otherwise, and a stronger
    /// `contrast` alpha under Increase Contrast when one is given.
    private static func dynamic(dark: NSColor, light: NSColor, contrast: CGFloat? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let color = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            guard let contrast, NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else {
                return color
            }
            return color.withAlphaComponent(contrast)
        }
    }

    private static func srgb(_ r: Int, _ g: Int, _ b: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: alpha)
    }

    /// Ink (#161311) / paper (#f4f1ed): a window with no glass behind it.
    static let canvasColor = dynamic(dark: srgb(22, 19, 17), light: srgb(244, 241, 237))
    /// The canvas over a material: see-through enough to take the wallpaper's
    /// colour, opaque enough that body text clears 9:1 and `ink2` 4.5:1 even
    /// if the material passed pure black or white, which it never does.
    static let canvasTintColor = dynamic(
        dark: srgb(20, 17, 16, alpha: 0.86), light: srgb(244, 241, 237, alpha: 0.84))
    /// An opaque elevated plate (#201d1b / #ffffff), for a surface that
    /// floats over other content: a chart callout, a transcript sheet.
    static let cardColor = dynamic(dark: srgb(32, 29, 27), light: .white)
    /// A card's glass, lit from the top.
    static let glassTopColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.075), light: NSColor.white.withAlphaComponent(0.90))
    static let glassFootColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.045), light: NSColor.white.withAlphaComponent(0.72))
    /// The light on a pane's edge (`GlassRim`), at its brightest.
    static let rimColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.22), light: NSColor.white.withAlphaComponent(0.95))
    /// Wells: fields, editors, segmented tracks. White 6 % / ink 4.5 %.
    static let raisedColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.06), light: srgb(29, 26, 24, alpha: 0.045))
    /// A key standing proud of a well: the selected segment, a keycap.
    static let keyColor = dynamic(dark: NSColor.white.withAlphaComponent(0.16), light: .white)

    /// The rail's tint over its own material: thinner than the canvas's, so
    /// the rail is the most see-through surface in the window. Its titles
    /// still clear 5:1 at the same pure black or white extreme.
    static let sidebarColor = dynamic(
        dark: srgb(28, 25, 23, alpha: 0.76),
        light: srgb(255, 254, 252, alpha: 0.72))
    /// The rail's ambient shadow.
    static let railShadowColor = dynamic(
        dark: NSColor.black.withAlphaComponent(0.26), light: srgb(29, 26, 24, alpha: 0.10))
    /// Selected sidebar row, hover and quiet button fill: white 11 % on dark /
    /// ink 7.5 % on light.
    static let sidebarSelectionColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.11),
        light: srgb(29, 26, 24, alpha: 0.075))
    /// A sidebar row under the pointer, white 5 % on dark / ink 4 % on
    /// light: half the selection's weight, so hover never reads as selected.
    static let sidebarHoverColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.05),
        light: srgb(29, 26, 24, alpha: 0.04))
    /// Hairline for card edges and dividers, white 7 % / ink 6 %. Increase
    /// Contrast takes it to 35 %.
    static let hairlineColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.07),
        light: srgb(29, 26, 24, alpha: 0.06), contrast: 0.35)
    /// A card's ambient shadow: ink 5 % on light. None on dark, where a
    /// shadow would show through the glass and grey it.
    static let cardShadowColor = dynamic(
        dark: .clear, light: srgb(29, 26, 24, alpha: 0.05))
    /// The card's contact shadow, the crisp edge where it meets the ground.
    static let cardContactShadowColor = dynamic(
        dark: .clear, light: srgb(29, 26, 24, alpha: 0.05))
    /// The stronger hairline, 16 %: a callout's edge, an unlit mark.
    static let hairlineStrongColor = dynamic(
        dark: NSColor.white.withAlphaComponent(0.16),
        light: srgb(29, 26, 24, alpha: 0.16), contrast: 0.5)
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

    static let canvas = Color(nsColor: canvasColor)
    static let canvasTint = Color(nsColor: canvasTintColor)
    static let card = Color(nsColor: cardColor)
    static let raised = Color(nsColor: raisedColor)
    static let key = Color(nsColor: keyColor)
    static let sidebar = Color(nsColor: sidebarColor)
    static let sidebarSelection = Color(nsColor: sidebarSelectionColor)
    static let sidebarHover = Color(nsColor: sidebarHoverColor)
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
}

/// Corner radii. Nested surfaces stay concentric (outer = inner + padding).
enum VeloraRadius {
    static let control: CGFloat = 6   // keycaps, chips, small buttons
    static let tile: CGFloat = 8      // icon tiles, thumbnails, rows
    static let row: CGFloat = 10      // sidebar rows
    static let card: CGFloat = 16     // cards and sheets
    static let sidebar: CGFloat = 18  // the floating glass sidebar
    static let capsule: CGFloat = 14  // 28 pt capsule buttons
    static let window: CGFloat = 18   // cosmetic only; AppKit owns the corners
}

/// Coloured icon tile with a white symbol: 22 pt in the sidebar (radius 6),
/// 26 pt in the Modes rail (radius 7), 34 pt in a mode's header (radius 9).
/// Lit like a macOS app icon: a soft light falling from the top, a 0.5 pt
/// inner highlight on the upper rim, and a hairline of shade under the
/// symbol so the glyph sits on the plate rather than floating over it.
struct IconTile: View {
    let symbol: String
    let color: Color
    var side: CGFloat = 26

    /// White at the top fading to a faint shade at the foot.
    private static let gloss = LinearGradient(
        stops: [
            .init(color: .white.opacity(0.20), location: 0),
            .init(color: .white.opacity(0), location: 0.55),
            .init(color: .black.opacity(0.10), location: 1),
        ],
        startPoint: .top, endPoint: .bottom)
    /// The rim catches light at the top and none at the foot.
    private static let rim = LinearGradient(
        colors: [.white.opacity(0.32), .white.opacity(0.04)],
        startPoint: .top, endPoint: .bottom)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: (side * 0.27).rounded(), style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: (side * 0.55).rounded(), weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
            .frame(width: side, height: side)
            .background {
                ZStack {
                    shape.fill(color)
                    shape.fill(Self.gloss)
                }
            }
            .overlay(shape.strokeBorder(Self.rim, lineWidth: 0.5).allowsHitTesting(false))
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
    static let stats = hex(0xE78A45)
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

/// The app's segmented control: a shallow track, the selected segment a
/// `key` pill standing proud of it with a soft shadow. Use it wherever a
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The one selection pill, which slides between segments.
    @Namespace private var pillSpace
    @State private var hovered: Value?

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
        .animation(VeloraMotion.unlessReduced(VeloraMotion.glide, reduceMotion), value: selection)
        .animation(VeloraMotion.quick, value: hovered)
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

    /// The selected segment's raised pill: the key fill, a soft drop
    /// shadow and a hairline rim, so it reads as a key sitting proud of the
    /// well. One instance, matched across segments, so a new selection
    /// slides there instead of blinking.
    private var pill: some View {
        Self.segmentShape
            .fill(VeloraPanel.key)
            .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
            .overlay(Self.segmentShape.strokeBorder(VeloraPanel.hairline, lineWidth: 0.5))
            .matchedGeometryEffect(id: "segment-pill", in: pillSpace)
    }

    private func segment(_ option: Option) -> some View {
        let selected = option.value == selection
        let hovering = !selected && hovered == option.value && isEnabled
        return Button {
            selection = option.value
        } label: {
            Text(option.title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(
                    selected || hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(VeloraPanel.ink2))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background {
                    if selected {
                        pill
                    } else if hovering {
                        Self.segmentShape.fill(VeloraPanel.sidebarHover)
                    }
                }
                .contentShape(Self.segmentShape)
        }
        .buttonStyle(.pressable(scale: VeloraMotion.pressScale))
        .onHover { inside in
            if inside {
                hovered = option.value
            } else if hovered == option.value {
                hovered = nil
            }
        }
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
    /// The shallow well a field, an editor, a chip or a preview box sits in
    /// on a card: the `raised` fill and a hairline half as strong as a
    /// card's, so a well never reads as a box in a box.
    func veloraWell(radius: CGFloat = VeloraRadius.tile, focused: Bool = false) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(VeloraPanel.raised))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(VeloraPanel.hairline, lineWidth: 0.5))
        .veloraFocusRing(focused, radius: radius)
    }

    /// The one keyboard-focus mark: the sidebar's thin accent ring, on the
    /// shape of the control it belongs to. Plain text fields draw no AppKit
    /// ring, so a field that takes typing shows this one instead.
    func veloraFocusRing(_ focused: Bool, radius: CGFloat) -> some View {
        overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    VeloraBrand.accent.opacity(SidebarRowChrome.focusRingOpacity),
                    lineWidth: SidebarRowChrome.focusRingWidth)
                .opacity(focused ? 1 : 0)
                .allowsHitTesting(false))
    }

    /// The card surface, radius 16: a sheet of glass over the window's
    /// backdrop. A translucent fill lit from the top, a whisper hairline, a
    /// specular rim, and on light a contact shadow under a soft ambient one.
    /// Drawn, not a material: the content layer scrolls, and Apple keeps
    /// Liquid Glass for the controls floating above it.
    func veloraCard(radius: CGFloat = VeloraRadius.card) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(nsColor: VeloraPanel.glassTopColor), Color(nsColor: VeloraPanel.glassFootColor)],
                    startPoint: .top, endPoint: .bottom))
                .shadow(color: Color(nsColor: VeloraPanel.cardContactShadowColor), radius: 1, x: 0, y: 0.5)
                .shadow(color: Color(nsColor: VeloraPanel.cardShadowColor), radius: 14, x: 0, y: 6))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(VeloraPanel.hairline, lineWidth: 1)
                .allowsHitTesting(false))
        .overlay(GlassRim(radius: radius))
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
                            .fill(VeloraPanel.key)
                            .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5))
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
    static let sidebarWidth: CGFloat = 212
    /// Room left at the top of the glass sidebar for the traffic lights,
    /// which sit inside it under `.fullSizeContentView`.
    static let trafficLightClearance: CGFloat = 52
    /// Gap between the sidebar's outer edge and the detail column.
    static let sidebarGap: CGFloat = 16
    /// Drops the `PaneHeader` centre to 38 pt, clear of the window's edge.
    /// The traffic lights live in the rail's own glass, so the title keeps
    /// its own line instead of theirs; header controls still end inside the
    /// 52 pt title band.
    static let detailTop: CGFloat = 20
    static let detailTrailing: CGFloat = 36
    static let detailLeading: CGFloat = 24
    /// Room under the last card when a pane is scrolled to its end. The
    /// detail column itself has no bottom margin: `PaneScroll` runs to the
    /// window's edge.
    static let scrollFoot: CGFloat = 36
    /// Between a pane's header and its content.
    static let headerGap: CGFloat = 20
    /// Finder/Notes-style rail row (MainSidebar and SettingsSidebar).
    static let rowHeight: CGFloat = 36
    /// Gap between rail rows.
    static let rowSpacing: CGFloat = 4
    /// 22 pt well for the monochrome symbol and the coloured IconTile.
    static let symbolWell: CGFloat = 22
    /// SF Symbol point size inside the monochrome well.
    static let symbolSize: CGFloat = 16
    /// Inset inside and around the glass rail.
    static let railInset: CGFloat = 10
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
/// padded detail column on the right, over the glass backdrop. Callers put a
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
                .padding(.leading, WindowShellMetrics.detailColumnLeading)
        }
        .background(WindowBackdrop())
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
/// The selected row is always the neutral pill, never the accent, so the
/// row's coloured tile, its title and its key hint read the same whether
/// or not the list has keyboard focus. Focus adds a thin accent ring.
///
///     ┌──────────────────────────┐  selected: neutral pill
///     │ ▣  Modes            ⌘1   │  + focused: 1.5 pt accent ring
///     └──────────────────────────┘  hover (unselected): half-weight wash
struct SidebarRowFrame<Content: View>: View {
    let selected: Bool
    private let focus: SidebarFocus
    /// Set by a list that slides one pill between its rows: the selected
    /// row's pill (and its focus ring) is matched across rows in this
    /// namespace, so a new selection glides there. Nil draws the pill in
    /// place.
    private let pillSpace: Namespace.ID?
    private let content: Content
    @State private var hovering = false

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous)
    }

    init(
        selected: Bool, focus: SidebarFocus = .inactive, pillSpace: Namespace.ID? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.selected = selected
        self.focus = focus
        self.pillSpace = pillSpace
        self.content = content()
    }

    /// The selected pill with its focus ring: the neutral fill, never the
    /// accent; focus adds only the thin accent ring.
    private var pill: some View {
        Self.shape
            .fill(SidebarRowChrome.fill(selected: true, hovering: hovering))
            .overlay(GlassRim(radius: VeloraRadius.row + 1).opacity(0.5).padding(-1))
            .overlay {
                // The focus ring: thin and translucent, so it marks the row
                // without competing with the tile's colour.
                if SidebarRowChrome.showsFocusRing(selected: selected, focus: focus) {
                    Self.shape.strokeBorder(
                        VeloraBrand.accent.opacity(SidebarRowChrome.focusRingOpacity),
                        lineWidth: SidebarRowChrome.focusRingWidth)
                }
            }
    }

    var body: some View {
        content
            .padding(.horizontal, WindowShellMetrics.railInset)
            .frame(height: WindowShellMetrics.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if selected {
                    if let pillSpace {
                        pill.matchedGeometryEffect(id: SidebarRowChrome.pillID, in: pillSpace)
                    } else {
                        pill
                    }
                } else {
                    Self.shape.fill(SidebarRowChrome.fill(selected: false, hovering: hovering))
                        .animation(VeloraMotion.quick, value: hovering)
                }
            }
            .contentShape(Self.shape)
            .onHover { hovering = $0 }
    }
}

/// The sidebar row's fill and ring as plain rules, so a test can hold them:
/// no state of a row is ever filled with the accent.
enum SidebarRowChrome {
    static let focusRingWidth: CGFloat = 1.5
    static let focusRingOpacity: Double = 0.65
    /// The matched-geometry id of a list's one sliding pill.
    static let pillID = "sidebar-selection-pill"

    static func fill(selected: Bool, hovering: Bool) -> Color {
        if selected {
            return VeloraPanel.sidebarSelection
        }

        return hovering ? VeloraPanel.sidebarHover : .clear
    }

    static func showsFocusRing(selected: Bool, focus: SidebarFocus) -> Bool {
        selected && focus == .focused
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

/// The floating glass sidebar: inset 10 pt on every side, radius 18
/// (`SidebarSurface`). The caller fills it with `SidebarRow`s.
///
///     ┌ window ──────────────────────┐
///     │ ┌ 10 pt ┐                    │
///     │ │ ▒▒▒▒ │  ← glass, radius 18 │
///     │ │ ▒row▒ │                    │
///     │ │ ▒▒▒▒ │                     │
///     │ └──────┘                     │
///     └──────────────────────────────┘
struct FloatingSidebar<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WindowShellMetrics.rowSpacing) {
            content
        }
        .padding(WindowShellMetrics.railInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .modifier(SidebarSurface())
        .padding(WindowShellMetrics.railInset)
    }
}

/// One sidebar entry: a 22 pt coloured `IconTile` when `tint` is set (a
/// monochrome SF Symbol otherwise) and a 13 pt title on a 36 pt row.
/// `trailing` is for a hint such as the "⌘1" `Kbd`.
///
///     ┌──────────────────────────┐ 36 pt, radius 10
///     │ ▣  Modes            ⌘1   │
///     └──────────────────────────┘
struct SidebarRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let selected: Bool
    var focus = SidebarFocus.inactive
    var tint: Color?
    /// The list's sliding-pill namespace (`SidebarRowFrame`), if it has one.
    var pillSpace: Namespace.ID?
    @ViewBuilder var trailing: Trailing

    private var symbolStyle: AnyShapeStyle {
        selected ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.secondary)
    }

    var body: some View {
        SidebarRowFrame(selected: selected, focus: focus, pillSpace: pillSpace) {
            HStack(spacing: 10) {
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
                    .foregroundStyle(Color(nsColor: .labelColor))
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
        tint: Color? = nil, pillSpace: Namespace.ID? = nil
    ) {
        self.init(
            symbol: symbol, title: title, selected: selected, focus: focus, tint: tint,
            pillSpace: pillSpace
        ) {
            EmptyView()
        }
    }
}

/// Whether a sidebar list has keyboard focus. The selected row keeps its
/// neutral pill either way and gains a thin accent ring while its list has
/// focus (`SidebarRowFrame`); a ring around the whole list is never drawn.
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

/// Lets a snapshot draw the sidebar as it looks with keyboard focus: its
/// windows are never key, so the real state can't be reached there.
private struct SidebarFocusOverrideKey: EnvironmentKey {
    static let defaultValue: SidebarFocus? = nil
}

extension EnvironmentValues {
    var sidebarFocusOverride: SidebarFocus? {
        get { self[SidebarFocusOverrideKey.self] }
        set { self[SidebarFocusOverrideKey.self] = newValue }
    }
}

/// A pane's title: 26 pt regular serif (New York) with tightened tracking.
struct PaneTitle: View {
    let title: String
    var size: CGFloat = 26

    var body: some View {
        Text(title)
            .font(VeloraFont.serif(size))
            .tracking(-0.3)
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

/// The app's card: `veloraCard` glass, radius 16. The optional header sits
/// inside the card's top edge in small capitals, with an optional link or
/// hint on its trailing edge; rows are `GroupRow`s separated by
/// `GroupDivider`s; an optional footer sits below the card.
///
///     ┌───────────────────────────┐
///     │ SECTION              hint │  11 pt semibold caps · 12 pt hint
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
            // The header's room above has its answer below the last row.
            .padding(.bottom, header == nil ? 0 : VeloraSpacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .veloraCard()
            if let footer {
                SettingsFooter(footer)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, VeloraSpacing.cardInset)
            }
        }
    }
}

/// A card's header zone: the capital label and an optional trailing hint or
/// control. 18 pt above, 6 pt below, no rule: space separates the label
/// from its rows. `GroupCard` draws it; a card built by hand uses it so
/// every header in the app keeps one rhythm.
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
        HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
            CardHeaderLabel(title)
            Spacer(minLength: VeloraSpacing.s)
            trailing
        }
        .padding(.top, 18)
        .padding(.horizontal, VeloraSpacing.cardInset)
        .padding(.bottom, 6)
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

/// A card's header label: 11 pt semibold capitals in the quietest ink. The
/// string stays in its own case for VoiceOver and search.
struct CardHeaderLabel: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(VeloraPanel.ink3)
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

/// Hairline between two `GroupRow`s, from the rows' own text edge to edge:
/// it separates them without tying the card's sides together.
struct GroupDivider: View {
    var body: some View {
        CardDivider()
            .padding(.horizontal, VeloraSpacing.cardInset)
    }
}

/// One row of a `GroupCard`: 13 pt medium label with an optional 12 pt
/// secondary sub-caption, and a trailing control. At least 50 pt tall.
struct GroupRow<Trailing: View>: View {
    let label: String
    var sub: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.l) {
            VStack(alignment: .leading, spacing: 3) {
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
        .groupRowInsets()
    }
}

extension View {
    /// The room every row of a card takes, for a row built by hand.
    func groupRowInsets() -> some View {
        padding(.horizontal, VeloraSpacing.cardInset)
            .padding(.vertical, VeloraSpacing.rowInset)
            .frame(maxWidth: .infinity, minHeight: VeloraSpacing.rowMinHeight, alignment: .leading)
    }
}

extension View {
    /// Free-form content under a card's header: the card's text edge at the
    /// sides, less room above, where the header already leaves some.
    func cardBodyInsets() -> some View {
        padding(.horizontal, VeloraSpacing.cardInset)
            .padding(.top, VeloraSpacing.s)
            .padding(.bottom, VeloraSpacing.l)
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
        Chrome(configuration: configuration, isEnabled: isEnabled)
    }

    /// A view, not a modifier chain, so the button can track the pointer:
    /// hover lifts the fill a step, a press darkens it and sinks the
    /// capsule to `pressScale`, springing back on release.
    private struct Chrome: View {
        let configuration: Configuration
        let isEnabled: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        private var fill: Color {
            if configuration.isPressed {
                return Color.primary.opacity(CapsuleButtonStyle.pressedOpacity)
            }
            return VeloraPanel.selection
        }

        var body: some View {
            let pressed = configuration.isPressed && !reduceMotion
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, VeloraSpacing.m)
                .frame(height: CapsuleButtonStyle.height)
                .background {
                    ZStack {
                        CapsuleButtonStyle.shape.fill(fill)
                        // Hover: the same fill one step brighter on dark,
                        // one step deeper on light.
                        CapsuleButtonStyle.shape
                            .fill(Color.primary.opacity(0.05))
                            .opacity(hovering && isEnabled && !configuration.isPressed ? 1 : 0)
                    }
                }
                .opacity(isEnabled ? 1 : CapsuleButtonStyle.disabledOpacity)
                .contentShape(CapsuleButtonStyle.shape)
                .scaleEffect(pressed ? VeloraMotion.pressScale : 1)
                .onHover { hovering = $0 }
                .animation(VeloraMotion.quick, value: hovering)
                .animation(VeloraMotion.unlessReduced(VeloraMotion.press, reduceMotion), value: configuration.isPressed)
        }
    }
}

/// 28 pt primary capsule: accent fill (sky on dark, sky-deep on light) with
/// ink / white text, 12 pt semibold. Dims when disabled, since a custom
/// style gets no disabled look for free (onboarding's Continue waits on a
/// permission grant). Lit from above like the icon tiles: a soft sheen on
/// the top half and a faint accent glow under it; hover brightens, a press
/// sinks it.
struct PrimaryCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    private static var height: CGFloat { 28 }
    private static var pressedOpacity: Double { 0.85 }
    private static var disabledOpacity: Double { 0.4 }
    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.capsule, style: .continuous)
    }
    private static let sheen = LinearGradient(
        stops: [
            .init(color: .white.opacity(0.18), location: 0),
            .init(color: .white.opacity(0), location: 0.6),
        ],
        startPoint: .top, endPoint: .bottom)

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: Configuration
        let isEnabled: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let pressed = configuration.isPressed && !reduceMotion
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeloraPanel.onAccent)
                .padding(.horizontal, VeloraSpacing.m)
                .frame(height: PrimaryCapsuleButtonStyle.height)
                .background {
                    ZStack {
                        PrimaryCapsuleButtonStyle.shape.fill(VeloraBrand.accent)
                        PrimaryCapsuleButtonStyle.shape.fill(PrimaryCapsuleButtonStyle.sheen)
                        PrimaryCapsuleButtonStyle.shape
                            .fill(Color.white.opacity(0.08))
                            .opacity(hovering && isEnabled ? 1 : 0)
                    }
                    .opacity(configuration.isPressed ? PrimaryCapsuleButtonStyle.pressedOpacity : 1)
                    .shadow(
                        color: VeloraBrand.accent.opacity(isEnabled ? 0.22 : 0),
                        radius: hovering ? 5 : 3, y: 1)
                }
                .opacity(isEnabled ? 1 : PrimaryCapsuleButtonStyle.disabledOpacity)
                .contentShape(PrimaryCapsuleButtonStyle.shape)
                .scaleEffect(pressed ? VeloraMotion.pressScale : 1)
                .onHover { hovering = $0 }
                .animation(VeloraMotion.quick, value: hovering)
                .animation(VeloraMotion.unlessReduced(VeloraMotion.press, reduceMotion), value: configuration.isPressed)
        }
    }
}

/// A plain button that answers a press: the label sinks to `scale` and
/// springs back. For rows and cards whose own fill already says hover and
/// selection (mode rail rows, context cards, template rows). Draws nothing
/// else, like `.plain`.
struct VeloraPressStyle: ButtonStyle {
    var scale: CGFloat = VeloraMotion.pressScaleLarge

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, scale: scale)
    }

    private struct Chrome: View {
        let configuration: Configuration
        let scale: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
                .animation(VeloraMotion.unlessReduced(VeloraMotion.press, reduceMotion), value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == VeloraPressStyle {
    /// `.buttonStyle(.pressable)`: a row or card that sinks 1.5 % on press.
    static var pressable: VeloraPressStyle { VeloraPressStyle() }

    /// `.buttonStyle(.pressable(scale: 0.97))` for a small control.
    static func pressable(scale: CGFloat) -> VeloraPressStyle { VeloraPressStyle(scale: scale) }
}

/// The label of a button that confirms what it did in place: "Copy" turns
/// into "✓ Copied" for a moment, the checkmark springing in green and the
/// title interpolating, then turns back. With an idle `symbol` the icon
/// morphs into the check; without one the check grows in beside the title.
///
///     Button(action: copy) {
///         VeloraConfirmLabel("Copy Image", done: "Copied", symbol: "doc.on.doc", confirmed: copied)
///     }
struct VeloraConfirmLabel: View {
    let title: String
    let done: String
    var symbol: String?
    let confirmed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ title: String, done: String, symbol: String? = nil, confirmed: Bool) {
        self.title = title
        self.done = done
        self.symbol = symbol
        self.confirmed = confirmed
    }

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: confirmed ? "checkmark" : symbol)
                    .fontWeight(confirmed ? .bold : .regular)
                    .foregroundStyle(confirmed ? AnyShapeStyle(VeloraStatus.success) : AnyShapeStyle(.primary))
                    .contentTransition(.symbolEffect(.replace))
            } else if confirmed {
                Image(systemName: "checkmark")
                    .fontWeight(.bold)
                    .foregroundStyle(VeloraStatus.success)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            Text(L10n.text(confirmed ? done : title))
                .contentTransition(.interpolate)
        }
        .animation(VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion), value: confirmed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text(confirmed ? done : title))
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
