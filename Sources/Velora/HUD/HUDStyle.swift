import AppKit
import SwiftUI

/// Velora's spacing scale. Every HUD inset and gap (and the settings /
/// onboarding layout constants) picks from these steps so padding stays
/// consistent across the app instead of accreting one-off values.
enum VeloraSpacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    /// Between the cards of a pane.
    static let section: CGFloat = 24
    /// A card's text edge, on both sides.
    static let cardInset: CGFloat = 18
    /// Above and below a card row's text, and the row's least height.
    static let rowInset: CGFloat = 11
    static let rowMinHeight: CGFloat = 50
}

/// Brand v2 palette sampled from `Resources/branding/velora-mark.svg`:
/// a sky-blue plate (deep sky → sky) behind the white serif mark, closed by
/// an apricot full stop. Sky is the one accent; apricot is reserved for the
/// headline's full stop and "learned" moments, never for status. The HUD
/// borrows the hue as a whisper, not a costume.
enum VeloraBrand {
    /// Raw sRGB components so per-bar colors can be blended by hand
    /// (`Color.mix` needs macOS 15; the deployment target is 14).
    struct RGB {
        let r: Double
        let g: Double
        let b: Double

        var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: 1) }

        /// Same components as an `NSColor`, for appearance-aware colours.
        var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    }

    /// Sky-deep (#0f74c5): the plate's midpoint; the accent on light surfaces.
    static let skyDeep = RGB(r: 15 / 255, g: 116 / 255, b: 197 / 255)
    /// Sky (#4dacf6): the plate's bright end; the accent on dark surfaces.
    static let sky = RGB(r: 77 / 255, g: 172 / 255, b: 246 / 255)
    /// Plate origin (#0b5ea0): only the icon gradient starts here.
    static let skyPlate = RGB(r: 11 / 255, g: 94 / 255, b: 160 / 255)
    /// Link colour on dark surfaces (#71bfff), a step lighter than sky.
    static let skyLink = RGB(r: 113 / 255, g: 191 / 255, b: 255 / 255)
    /// Apricot (#e78a45, the full stop in the mark) on dark surfaces.
    static let apricot = RGB(r: 231 / 255, g: 138 / 255, b: 69 / 255)
    /// Apricot-deep (#c06325): the same accent on light surfaces.
    static let apricotDeep = RGB(r: 192 / 255, g: 99 / 255, b: 37 / 255)

    /// Picks the dark-appearance colour under `.darkAqua`, the light one
    /// otherwise, so one token reads correctly on both grounds.
    private static func dynamic(dark: RGB, light: RGB) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? dark.nsColor : light.nsColor
        })
    }

    /// The accent: sky on dark, sky-deep on light.
    static let accent = dynamic(dark: sky, light: skyDeep)
    /// The warm accent: apricot on dark, apricot-deep on light.
    static let warm = dynamic(dark: apricot, light: apricotDeep)
    /// Text links: a lighter sky on dark, sky-deep on light.
    static let link = dynamic(dark: skyLink, light: skyDeep)

    /// The icon plate gradient (top-leading #0b5ea0 → #0f74c5 → bottom-
    /// trailing #4dacf6), matching the app icon.
    static var iconGradient: LinearGradient {
        LinearGradient(
            colors: [skyPlate.color, skyDeep.color, sky.color],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Linear interpolation between two brand colors.
    static func lerp(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        let clamped = min(max(t, 0), 1)
        return RGB(
            r: a.r + (b.r - a.r) * clamped,
            g: a.g + (b.g - a.g) * clamped,
            b: a.b + (b.b - a.b) * clamped)
    }

    /// Waveform bar color at horizontal fraction `t` (0 = leading edge,
    /// 1 = trailing edge): sky-deep→sky, blended 90 % toward white in dark
    /// mode / 75 % toward black in light mode so bars stay high-contrast
    /// with only a subtle brand tint.
    static func barColor(fraction: Double, darkMode: Bool) -> Color {
        let brand = lerp(skyDeep, sky, fraction)
        let blended = darkMode
            ? lerp(brand, RGB(r: 1, g: 1, b: 1), 0.90)
            : lerp(brand, RGB(r: 0, g: 0, b: 0), 0.75)
        return blended.color
    }
}

/// Semantic status colors. One color per meaning, everywhere: never bare
/// `.orange` / `.red` / `.green` at a call site.
enum VeloraStatus {
    /// Warning glyphs, badges and dots (non-text needs 3:1).
    static let warning = Color(nsColor: .systemOrange)
    /// Warning as text. systemOrange measures 1.9:1 on a light card, under
    /// the 4.5:1 text needs, so light mode uses burnt orange (#a34a00,
    /// 5.1:1); dark keeps systemOrange (6.7:1).
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemOrange : warningTextLight
    })
    static let danger = Color(nsColor: .systemRed)
    static let success = Color(nsColor: .systemGreen)
    /// Success as text. systemGreen is about 2.2:1 on a light card, so
    /// light mode uses a deep green (#1a7f37, 5.1:1); dark keeps
    /// systemGreen.
    static let successText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemGreen : successTextLight
    })
    /// Danger as text: a deeper red on light (#c0271d, 5.6:1), systemRed on
    /// dark.
    static let dangerText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemRed : dangerTextLight
    })

    private static let warningTextLight = NSColor(
        srgbRed: 163 / 255, green: 74 / 255, blue: 0, alpha: 1)
    private static let successTextLight = NSColor(
        srgbRed: 26 / 255, green: 127 / 255, blue: 55 / 255, alpha: 1)
    private static let dangerTextLight = NSColor(
        srgbRed: 192 / 255, green: 39 / 255, blue: 29 / 255, alpha: 1)
}

/// Proofread diff colours on the always-dark HUD: deletions red, insertions
/// green, each on a ground of its own status colour. Dark-mode systemRed
/// (#ff453a) measures about 4.4:1 on its red ground, under the 4.5:1 that
/// 12 pt text needs, so the deleted words lift 35 % toward white (#ff8c85,
/// about 6:1). systemGreen already clears 6:1 on its ground.
enum HUDDiffPalette {
    private static let systemRedDark = VeloraBrand.RGB(r: 1, g: 69 / 255, b: 58 / 255)
    private static let removedLift = 0.35

    static let removedText = VeloraBrand.lerp(
        systemRedDark, VeloraBrand.RGB(r: 1, g: 1, b: 1), removedLift
    ).color
    static let addedText = VeloraStatus.success
    static let removedGround = VeloraStatus.danger.opacity(0.2)
    static let addedGround = VeloraStatus.success.opacity(0.2)
}

/// Motion scale. Every `withAnimation` / `.animation` picks one of these.
enum VeloraMotion {
    /// Hover, press, highlight.
    static let quick: Animation = .easeOut(duration: 0.15)
    /// State changes inside a view (toggle, swap, fade).
    static let standard: Animation = .easeOut(duration: 0.25)
    /// Capsule/geometry changes in the HUD and page transitions.
    static let spring: Animation = .spring(response: 0.28, dampingFraction: 0.82)
    /// Larger repositioning (HUD morph, onboarding step).
    static let springSlow: Animation = .spring(response: 0.36, dampingFraction: 0.84)
    /// The pill following a new app or mode: width, icon and label together.
    static let modeSwitch: Animation = .spring(response: 0.30, dampingFraction: 0.84)
    /// A selection pill sliding to its new row or segment (sidebar,
    /// segmented controls, the HUD's mode strip).
    static let glide: Animation = .spring(response: 0.32, dampingFraction: 0.86)
    /// A control going down under the pointer and springing back.
    static let press: Animation = .spring(response: 0.22, dampingFraction: 0.7)
    /// How far a pressed control sinks: 0.97 for a capsule button, 0.985
    /// for a row or card, so large surfaces barely move.
    static let pressScale: CGFloat = 0.97
    static let pressScaleLarge: CGFloat = 0.985

    /// `animation`, or nil when the user asked for reduced motion: the state
    /// still changes, it just doesn't move.
    static func unlessReduced(_ animation: Animation, _ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// Obsidian Glass HUD surface & semantic waveform tokens. Replaces the flat
/// navy wash with a neutral high-contrast graphite material, hairline top
/// specular edge, dual-channel meeting colors, and Aurora finalizing accents.
enum HUDPalette {
    /// Deep neutral obsidian graphite (#101218) — crisp over both light and
    /// dark macOS desktops without casting a muddy blue tint.
    static let obsidian = Color(.sRGB, red: 16 / 255, green: 18 / 255, blue: 24 / 255, opacity: 1)
    /// Subtle tonal footer ground inside the Live View Card.
    static let footerWash = Color.white.opacity(0.032)
    /// Dual-channel meeting waveform colors: warm coral for your mic, cool
    /// sky-cyan for Mac/remote audio.
    static let meetingMic = Color(.sRGB, red: 1.0, green: 118 / 255, blue: 102 / 255, opacity: 1)
    static let meetingSystem = Color(.sRGB, red: 84 / 255, green: 204 / 255, blue: 242 / 255, opacity: 1)
    /// Aurora finalizing ribbon palette (inner sky, mid violet, outer cyan).
    static let auroraInner = Color(.sRGB, red: 92 / 255, green: 158 / 255, blue: 1.0, opacity: 1)
    static let auroraMid = Color(.sRGB, red: 155 / 255, green: 130 / 255, blue: 1.0, opacity: 1)
    static let auroraOuter = Color(.sRGB, red: 61 / 255, green: 217 / 255, blue: 214 / 255, opacity: 1)
}

/// The body of a floating HUD surface: live glass under smoked obsidian,
/// lit from above. The smoke thins toward the top, where the glass shows
/// most; at its thinnest (76 %) secondary text still clears 4.5:1 over
/// pure white. Reduce Transparency closes it.
struct HUDGlass<S: InsettableShape>: View {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
            }
            shape.fill(LinearGradient(
                colors: [
                    HUDPalette.obsidian.opacity(reduceTransparency ? 0.97 : 0.76),
                    HUDPalette.obsidian.opacity(reduceTransparency ? 0.97 : 0.90),
                ],
                startPoint: .top, endPoint: .bottom))
            // The dome: light pooling in the upper half of the glass.
            shape.fill(LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.10), location: 0),
                    .init(color: .white.opacity(0.03), location: 0.45),
                    .init(color: .clear, location: 0.75),
                ],
                startPoint: .top, endPoint: .bottom))
        }
    }
}

/// The edge of a floating HUD surface, two strokes: an outer bevel that
/// catches light on top, dies at the shoulder and returns faintly at the
/// foot, and a softer inner rim one point in, which gives the glass its
/// thickness.
struct HUDGlassRim<S: InsettableShape>: View {
    let shape: S
    /// Brightens the bevel, as under the pointer.
    var lit = false

    var body: some View {
        ZStack {
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(lit ? 0.72 : 0.58), location: 0),
                        .init(color: .white.opacity(lit ? 0.30 : 0.20), location: 0.22),
                        .init(color: .white.opacity(lit ? 0.16 : 0.09), location: 0.6),
                        .init(color: .white.opacity(lit ? 0.30 : 0.20), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
            shape.inset(by: 1).strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.12), .clear],
                    startPoint: .top, endPoint: .center),
                lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

extension View {
    /// A key drawn on the HUD's glass: a translucent cap, lit on top. `tint`
    /// lights the key for the mode it already names.
    func hudKeycap(radius: CGFloat = 5, tint: Color = .white) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(LinearGradient(
            colors: [tint.opacity(0.20), tint.opacity(0.10)], startPoint: .top, endPoint: .bottom)))
        .overlay(shape.strokeBorder(
            LinearGradient(
                colors: [tint.opacity(0.42), tint.opacity(0.12)], startPoint: .top, endPoint: .bottom),
            lineWidth: 0.75))
    }
}

/// HUD capsule geometry. Recording stays a single row; only deliberate state
/// changes (success, error, notice) alter the width.
enum HUDGeometry {
    static let height: CGFloat = 56
    /// Live Transcript Card height: up to 3 gliding lines of live words with a
    /// soft top fade mask over a unified mode/AirPods/timer/action footer.
    static let liveCardHeight: CGFloat = 124
    static let minListeningWidth: CGFloat = 280
    static let maxListeningWidth: CGFloat = 420
    static let insertedDiameter: CGFloat = height

    /// Minimum error pill width. Longer concrete reasons grow up to the same
    /// proven capsule ceiling as Action progress instead of truncating beside
    /// Retry Action.
    static let errorWidth: CGFloat = 320

    static func errorWidth(for message: String) -> CGFloat {
        let messageWidth = textWidth(
            message, font: .systemFont(ofSize: 12, weight: .medium))
        let actionFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let actionWidth = max(
            textWidth("Retry Action", font: actionFont),
            textWidth("Open Settings", font: actionFont),
            textWidth("Open", font: actionFont)
                + elementGap
                + textWidth("Retry", font: actionFont))
        let desired = contentInsetH * 2
            + 14
            + elementGap * 3
            + messageWidth
            + actionWidth
        return min(max(desired, errorWidth), maxListeningWidth)
    }

    /// Capsule content insets and gaps.
    static let contentInsetH: CGFloat = VeloraSpacing.l
    static let contentInsetV: CGFloat = VeloraSpacing.m
    static let elementGap: CGFloat = VeloraSpacing.s

    /// Original 24-bar waveform footprint.
    static let waveformSize = CGSize(width: 120, height: 32)
    static let dotDiameter: CGFloat = 8
    static let timerFont = NSFont.monospacedDigitSystemFont(
        ofSize: 11, weight: .regular)
    static let recordingClusterWidth =
        dotDiameter + VeloraSpacing.s + waveformSize.width
    /// The timer's reserved width grows with its widest text, so a long take
    /// widens the capsule once, at the hour, instead of clipping the digits.
    enum TimerTier: Equatable {
        case minutes, hours, tensOfHours

        init(seconds: Int) {
            switch max(0, seconds) {
            case ..<3_600: self = .minutes
            case ..<36_000: self = .hours
            default: self = .tensOfHours
            }
        }

        var widestText: String {
            switch self {
            case .minutes: return "59:59"
            case .hours: return "9:59:59"
            case .tensOfHours: return "99:59:59"
            }
        }
    }

    static func recordingTimerWidth(_ tier: TimerTier) -> CGFloat {
        textWidth(tier.widestText, font: timerFont)
    }
    static let meetingTimerWidth: CGFloat = 52
    static let meetingTitleWidth: CGFloat = 112
    static let meetingStopButtonSide: CGFloat = 22
    static let meetingContentSlack: CGFloat = 10
    static let meetingWidth: CGFloat =
        contentInsetH * 2
        + dotDiameter
        + meetingTitleWidth
        + meetingTimerWidth
        + meetingStopButtonSide
        + VeloraSpacing.s * 3
        + meetingContentSlack
    /// Detected-start and uncertain-end actions need a title, context, and two
    /// explicit choices. They may use the existing maximum capsule width but
    /// never alter the proven compact recording geometry above.
    static let meetingPromptWidth: CGFloat = maxListeningWidth
    static let meetingPromptIconSide: CGFloat = 24
    static let chipIconSide: CGFloat = 22
    static let chipIconCornerRadius: CGFloat = VeloraRadius.control
    static let maximumChipWidth =
        maxListeningWidth / 2
        - contentInsetH
        - recordingClusterWidth / 2
        - VeloraSpacing.s

    /// The live card's chip sits in a plate with 7 pt of padding each side,
    /// after the footer's 14 pt inset, the 12 pt dot and the 8 pt gap.
    static let liveChipLimit: CGFloat = 112
    static let liveChipPadding: CGFloat = 7
    static let liveFooterHeight: CGFloat = 38
    static let liveChipOriginX: CGFloat = 14 + 12 + VeloraSpacing.s

    /// Chevron on a chip that opens the mode strip.
    static let chipChevronWidth: CGFloat = 8
    static let chipChevronGap: CGFloat = 3
    /// Core Text measures a hair under what SwiftUI lays out; without this a
    /// name that exactly fits still loses its last letter to "…".
    static let chipTextSlack: CGFloat = 2
    static let siteFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)

    /// Room for the label inside a chip that may be `limit` wide.
    static func chipLabelLimit(hasIcon: Bool, switchable: Bool, limit: CGFloat) -> CGFloat {
        limit
            - (hasIcon ? chipIconSide + VeloraSpacing.xs : 0)
            - (switchable ? chipChevronGap + chipChevronWidth : 0)
    }

    /// The label column: the mode name, over the website when there is one,
    /// cut to what the chip can hold.
    static func chipLabelWidth(
        modeName: String, siteName: String?, hasIcon: Bool, switchable: Bool,
        limit: CGFloat = maximumChipWidth
    ) -> CGFloat {
        let wanted = max(
            textWidth(modeName, font: chipFont),
            textWidth(siteName ?? "", font: siteFont)) + chipTextSlack
        return min(wanted, chipLabelLimit(hasIcon: hasIcon, switchable: switchable, limit: limit))
    }

    /// The whole chip: icon, label column, chevron. Never wider than `limit`.
    static func chipWidth(
        for context: HUDSessionContext?, limit: CGFloat = maximumChipWidth
    ) -> CGFloat {
        guard let context else { return 0 }
        let hasIcon = context.appIcon != nil
        return (hasIcon ? chipIconSide + VeloraSpacing.xs : 0)
            + chipLabelWidth(
                modeName: context.modeName, siteName: context.siteName, hasIcon: hasIcon,
                switchable: context.switchable, limit: limit)
            + (context.switchable ? chipChevronGap + chipChevronWidth : 0)
    }

    /// The surface every state draws on. Its corner radius is the pill's
    /// half-height, so any state 56 pt tall or shorter is a stadium (SwiftUI
    /// clamps the radius to half the shorter side), and the taller Proofread
    /// card keeps the pill's round ends at its corners. Circular, not
    /// continuous: at a radius of half the height the continuous shape
    /// strokes and shadows a straight edge that stands out from each end,
    /// which drew a faint vertical line beside the pill in every state.
    static let cornerRadius: CGFloat = height / 2
    static var surface: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .circular)
    }

    /// Proofread diff card: the widest capsule, a status line over up to
    /// three wrapped lines of changes. The line count is measured once on
    /// entry, so nothing reflows while the card is up.
    ///
    ///   ╭─────────────────────────────────────────────╮  ┬ contentInsetV
    ///   │ ✓ Spelling and grammar fixed                │  ┼ diffLineHeight
    ///   │                                             │  ┼ diffRowGap
    ///   │ Their They're going too to the stor store   │  ┼ diffLineHeight × lines
    ///   ╰─────────────────────────────────────────────╯  ┴ contentInsetV
    ///
    /// Three lines make an 88 pt card. Centred on the 56 pt pill it grows
    /// 16 pt each way, inside the 20 pt screen inset of top and bottom
    /// presets, and the 160 pt panel still holds its 26 pt shadow.
    static let diffWidth: CGFloat = maxListeningWidth
    static let diffMaxLines = 3
    static let diffFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let diffRowGap: CGFloat = VeloraSpacing.xs
    private static let diffFontLineHeight = NSLayoutManager().defaultLineHeight(for: diffFont)
    static let diffLineHeight = ceil(diffFontLineHeight)

    static func diffHeight(lines: Int) -> CGFloat {
        let bodyLines = CGFloat(min(max(lines, 1), diffMaxLines))
        return contentInsetV * 2 + diffLineHeight * (1 + bodyLines) + diffRowGap
    }

    /// Lines `text` wraps to at the card's inner width, 1 to `diffMaxLines`.
    static func diffLines(_ text: String) -> Int {
        let bounds = (text as NSString).boundingRect(
            with: NSSize(
                width: diffWidth - contentInsetH * 2,
                height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: diffFont])
        let lines = Int((bounds.height / diffFontLineHeight).rounded())
        return min(max(lines, 1), diffMaxLines)
    }

    /// Idle standby pill (persistent HUD): a small capsule that morphs into
    /// the full listening capsule on click.
    static let standbySize = CGSize(width: 64, height: 30)

    /// Horizontal breathing room between the capsule and the panel edge for
    /// corner-anchored positions — covers the shadow (radius 20, y 6).
    static let panelEdgePadding: CGFloat = 24

    static let bodyFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let chipFont = NSFont.systemFont(ofSize: 11, weight: .medium)

    /// Exact minimum width of a recording row with enough room to balance the
    /// dot + waveform cluster between the app context and timer.
    static func controlRowWidth(chipWidth: CGFloat, timer: TimerTier = .minutes) -> CGFloat {
        let safeChipWidth = min(max(0, chipWidth), maximumChipWidth)
        let clusterHalf = recordingClusterWidth / 2
        let leadingHalf = safeChipWidth > 0
            ? safeChipWidth + VeloraSpacing.s + clusterHalf
            : clusterHalf
        let trailingHalf = clusterHalf + VeloraSpacing.s + recordingTimerWidth(timer)
        return contentInsetH * 2 + max(leadingHalf, trailingHalf) * 2
    }

    /// Widest the recording row can be and still hold every element:
    /// chip, gap, dot and waveform, gap, timer, between the two insets.
    static func recordingContentWidth(chipWidth: CGFloat, timer: TimerTier) -> CGFloat {
        contentInsetH * 2
            + min(max(0, chipWidth), maximumChipWidth)
            + (chipWidth > 0 ? VeloraSpacing.s : 0)
            + recordingClusterWidth
            + VeloraSpacing.s
            + recordingTimerWidth(timer)
    }

    // MARK: - Mode strip

    static let stripHeight: CGFloat = 36
    /// Between the strip and the capsule it belongs to.
    static let stripGap: CGFloat = VeloraSpacing.s + VeloraSpacing.xs
    /// The panel minus the capsule's edge padding: the strip never grows past it.
    static let stripMaxWidth: CGFloat = 500 - panelEdgePadding * 2
    static let stripFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let stripDigitFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    static let stripChipInset: CGFloat = 10
    static let stripSymbolSide: CGFloat = 14
    static let stripItemGap: CGFloat = 4
    /// A long mode name is cut here so one chip never owns the strip.
    static let stripNameLimit: CGFloat = 132

    /// The name's own box: its text, cut at the limit. The chip is exactly as
    /// wide as the geometry says, so the paging math and the view agree.
    static func stripNameWidth(_ item: HUDModeStrip.Item) -> CGFloat {
        min(textWidth(item.name, font: stripFont) + chipTextSlack, stripNameLimit)
    }

    static func stripItemWidth(_ item: HUDModeStrip.Item) -> CGFloat {
        let name = stripNameWidth(item)
        let digit = item.digit == nil ? 0 : VeloraSpacing.xs + 14
        return stripChipInset * 2 + stripSymbolSide + VeloraSpacing.xs + name + digit
    }

    /// The pinned title's footprint: leading pad, text, a gap before the chips.
    static func stripTitleWidth(_ strip: HUDModeStrip) -> CGFloat {
        strip.title.map {
            textWidth($0, font: stripFont) + chipTextSlack + VeloraSpacing.m + VeloraSpacing.xs
        } ?? 0
    }

    /// All chips on one row, gaps included.
    static func stripItemsWidth(_ strip: HUDModeStrip) -> CGFloat {
        strip.items.map(stripItemWidth).reduce(0, +)
            + stripItemGap * CGFloat(max(0, strip.items.count - 1))
    }

    /// What the strip needs to show every mode on one row, title included.
    static func stripContentWidth(_ strip: HUDModeStrip) -> CGFloat {
        VeloraSpacing.s * 2 + stripTitleWidth(strip) + stripItemsWidth(strip)
    }

    /// A row that cannot show every mode pages instead of scrolling: it shows
    /// whole chips only, with a chevron at each end that has more.
    static func stripOverflows(_ strip: HUDModeStrip) -> Bool {
        stripContentWidth(strip) > stripMaxWidth
    }

    static let stripHintWidth: CGFloat = 12

    /// The room the visible chips get once the title and both chevrons are paid for.
    static func stripChipsRoom(_ strip: HUDModeStrip) -> CGFloat {
        stripMaxWidth - VeloraSpacing.s * 2 - stripTitleWidth(strip) - stripHintWidth * 2
    }

    /// The chips shown, as a range into `strip.items`: the selected one and as
    /// many neighbours as fit, whole. Everything when the row fits.
    static func stripVisibleRange(_ strip: HUDModeStrip) -> Range<Int> {
        let items = strip.items
        guard stripOverflows(strip), !items.isEmpty else { return items.indices }
        let room = stripChipsRoom(strip)
        let widths = items.map(stripItemWidth)
        let anchor = strip.selectedID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
        var lo = anchor, hi = anchor
        var used = widths[anchor]
        var progressed = true
        while progressed {
            progressed = false
            if hi + 1 < items.count, used + stripItemGap + widths[hi + 1] <= room {
                hi += 1; used += stripItemGap + widths[hi]; progressed = true
            }
            if lo > 0, used + stripItemGap + widths[lo - 1] <= room {
                lo -= 1; used += stripItemGap + widths[lo]; progressed = true
            }
        }
        return lo..<(hi + 1)
    }

    /// The strip's width: its content, up to the panel; beyond that it scrolls.
    static func stripWidth(_ strip: HUDModeStrip) -> CGFloat {
        min(stripContentWidth(strip), stripMaxWidth)
    }

    // MARK: - Idle pill, pointer over it

    static let standbyExpandedHeight: CGFloat = standbySize.height
    static let standbyIconSide: CGFloat = 18
    static let standbyInset: CGFloat = 10
    static let standbyGlyphWidth: CGFloat = 14
    static let standbyChipLimit: CGFloat = 132

    /// The idle pill widened to name the app in front and its mode, with the
    /// waveform glyph still at the trailing end for the click that dictates.
    static func standbyExpandedWidth(_ context: HUDSessionContext) -> CGFloat {
        standbyInset * 2 + standbyChipWidth(context) + VeloraSpacing.s + standbyGlyphWidth
    }

    /// Icon, label, chevron: the part of the expanded pill that opens the strip.
    static func standbyChipWidth(_ context: HUDSessionContext) -> CGFloat {
        let hasIcon = context.appIcon != nil
        return (hasIcon ? standbyIconSide + VeloraSpacing.xs : 0)
            + chipLabelWidth(
                modeName: context.modeName, siteName: nil, hasIcon: hasIcon,
                switchable: true,
                limit: standbyChipLimit - (hasIcon ? standbyIconSide - chipIconSide : 0))
            + chipChevronGap + chipChevronWidth
    }

    static func recordingClusterCenterX(
        innerWidth: CGFloat, chipWidth: CGFloat, timerWidth: CGFloat
    ) -> CGFloat {
        let intervalStart = min(max(0, chipWidth), maximumChipWidth)
        let intervalEnd = innerWidth - max(0, timerWidth)
        return (intervalStart + intervalEnd) / 2
    }

    /// Width of a single-line string in `font`, rounded up to whole points.
    static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let bounds = (text as NSString).size(withAttributes: [.font: font])
        return ceil(bounds.width)
    }
}
