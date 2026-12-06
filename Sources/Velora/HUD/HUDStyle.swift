import AppKit
import SwiftUI

/// Velora's spacing scale. Every HUD inset and gap (and the settings /
/// onboarding layout constants) picks from these five steps so padding stays
/// consistent across the app instead of accreting one-off values.
enum VeloraSpacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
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

    private static let warningTextLight = NSColor(
        srgbRed: 163 / 255, green: 74 / 255, blue: 0, alpha: 1)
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
    /// Hairline border stroke around the floating capsule.
    static let hairline = Color.white.opacity(0.14)
    static let hairlineHover = Color.white.opacity(0.24)
    /// Top specular highlight simulating a machined glass rim.
    static let specularHighlight = Color.white.opacity(0.28)
    /// Dual-channel meeting waveform colors: warm coral for your mic, cool
    /// sky-cyan for Mac/remote audio.
    static let meetingMic = Color(.sRGB, red: 1.0, green: 118 / 255, blue: 102 / 255, opacity: 1)
    static let meetingSystem = Color(.sRGB, red: 84 / 255, green: 204 / 255, blue: 242 / 255, opacity: 1)
    /// Aurora finalizing ribbon palette (inner sky, mid violet, outer cyan).
    static let auroraInner = Color(.sRGB, red: 92 / 255, green: 158 / 255, blue: 1.0, opacity: 1)
    static let auroraMid = Color(.sRGB, red: 155 / 255, green: 130 / 255, blue: 1.0, opacity: 1)
    static let auroraOuter = Color(.sRGB, red: 61 / 255, green: 217 / 255, blue: 214 / 255, opacity: 1)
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
    static let recordingTimerWidth = textWidth("59:59", font: timerFont)
    static let maximumTimerWidth = textWidth("24:00:00", font: timerFont)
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

    /// The surface every state draws on. Its corner radius is the pill's
    /// half-height and its corners continuous, like `Capsule()`, so any state
    /// 56 pt tall or shorter renders pixel-identical to the capsule (SwiftUI
    /// clamps the radius to half the shorter side), and the taller Proofread
    /// card keeps the pill's round ends at its corners.
    static let cornerRadius: CGFloat = height / 2
    static var surface: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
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
    static func controlRowWidth(chipWidth: CGFloat) -> CGFloat {
        let safeChipWidth = min(max(0, chipWidth), maximumChipWidth)
        let clusterHalf = recordingClusterWidth / 2
        let leadingHalf = safeChipWidth > 0
            ? safeChipWidth + VeloraSpacing.s + clusterHalf
            : clusterHalf
        let trailingHalf = clusterHalf + VeloraSpacing.s + recordingTimerWidth
        return contentInsetH * 2 + max(leadingHalf, trailingHalf) * 2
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
