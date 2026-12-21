import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The shareable stats card: its content (numbers only), the brand mark, the
// card view, and the PNG renderer and exports behind Copy, Save and Share.

// MARK: - Content (aggregate-only by construction)

/// The share card's entire content. Every variable field is a number or a
/// fixed period enum; the renderer has no path to transcript, app, or contact
/// text (the selftest seeds sentinels and asserts they can't leak).
struct IntelligenceShareCard: Equatable {
    enum Period: String, Equatable {
        case today = "Today"
        case week = "Last 7 days"
        case month = "Last 30 days"
        case allTime = "All time"
    }

    let period: Period
    let words: Int
    let dictations: Int
    let minutesSaved: Int
    let currentStreakDays: Int
    /// Words per speaking minute; nil with too little speech to quote one.
    var speakingWPM: Int?

    struct Metric: Equatable {
        let value: String
        let label: String
    }

    static let title = "My Velora dictation stats"
    static let brand = "Velora"
    static let footer = "Dictated on my Mac with Velora"

    /// The card's one big number: the speaking speed, or the word count
    /// when there is too little speech to quote a speed.
    var hero: Metric {
        if let speakingWPM {
            return Metric(value: "\(speakingWPM)", label: "words per minute, spoken")
        }
        return Metric(value: Self.compact(words), label: words == 1 ? "word dictated" : "words dictated")
    }

    /// The row under the hero. Words move up to the hero when there is no
    /// speed, so they are never shown twice.
    var metrics: [Metric] {
        var lines: [Metric] = []
        if speakingWPM != nil {
            lines.append(Metric(value: Self.compact(words), label: "words"))
        }
        lines.append(Metric(value: StatsFormat.clock(minutes: minutesSaved), label: "saved"))
        lines.append(Metric(value: Self.compact(dictations), label: "dictations"))
        if currentStreakDays > 1 {
            lines.append(Metric(value: "\(currentStreakDays) days", label: "streak"))
        }
        return lines
    }

    /// Every string that can appear on a rendered card (privacy selftest).
    var renderedStrings: [String] {
        [Self.brand, period.rawValue, hero.value, hero.label, Self.footer]
            + metrics.flatMap { [$0.value, $0.label] }
    }

    /// "9,840" below ten thousand, "12.3k" from there on.
    static func compact(_ n: Int) -> String {
        n >= 10_000 ? String(format: "%.1fk", Double(n) / 1000) : HistoryJournal.grouped(n)
    }
}

// MARK: - Brand mark

/// The Velora mark: the white serif V and its apricot full stop on the sky
/// plate, drawn from the glyph in `Resources/branding/velora-mark.svg`
/// (`scripts/make-icon.py`). Vector, so it stays crisp in an exported image
/// and never depends on the bundle's icon file.
struct VeloraMark: View {
    var side: CGFloat = 28

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: side * Self.plateRadius, style: .continuous)
                .fill(VeloraBrand.iconGradient)
            VeloraMarkGlyph()
                .fill(.white)
            Circle()
                .fill(VeloraBrand.apricot.color)
                .frame(width: side * Self.dot.radius * 2, height: side * Self.dot.radius * 2)
                .position(x: side * Self.dot.x, y: side * Self.dot.y)
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    /// The macOS squircle's corner, as a share of the plate's side.
    private static let plateRadius: CGFloat = 0.225
    /// The full stop, in the plate's unit square.
    private static let dot: (x: CGFloat, y: CGFloat, radius: CGFloat) = (0.8285, 0.8354, 0.0583)
}

/// The mark's V in the plate's unit square.
private struct VeloraMarkGlyph: Shape {
    private enum Step {
        case move
        case line
        case curve
    }

    /// (step, end point, control point); the control is unused off a curve.
    private static let steps: [(Step, (CGFloat, CGFloat), (CGFloat, CGFloat))] = [
        (.move, (0.2724, 0.8938), (0.2724, 0.8938)),
        (.curve, (0.2637, 0.8906), (0.2681, 0.8938)),
        (.curve, (0.2594, 0.8765), (0.2594, 0.8873)),
        (.line, (0.2476, 0.1926), (0.2476, 0.1926)),
        (.curve, (0.2400, 0.1505), (0.2465, 0.1624)),
        (.curve, (0.2130, 0.1343), (0.2335, 0.1387)),
        (.line, (0.1990, 0.1311), (0.1990, 0.1311)),
        (.curve, (0.1861, 0.1182), (0.1861, 0.1279)),
        (.curve, (0.2044, 0.1063), (0.1861, 0.1063)),
        (.line, (0.3824, 0.1063), (0.3824, 0.1063)),
        (.curve, (0.3964, 0.1171), (0.3964, 0.1063)),
        (.curve, (0.3749, 0.1311), (0.3964, 0.1290)),
        (.line, (0.3533, 0.1333), (0.3533, 0.1333)),
        (.curve, (0.3279, 0.1446), (0.3349, 0.1343)),
        (.curve, (0.3209, 0.1786), (0.3209, 0.1548)),
        (.line, (0.3263, 0.6888), (0.3263, 0.6888)),
        (.curve, (0.3328, 0.7007), (0.3263, 0.6996)),
        (.curve, (0.3436, 0.6931), (0.3393, 0.7018)),
        (.line, (0.5798, 0.2012), (0.5798, 0.2012)),
        (.curve, (0.5604, 0.1333), (0.6100, 0.1397)),
        (.line, (0.5453, 0.1311), (0.5453, 0.1311)),
        (.curve, (0.5291, 0.1182), (0.5291, 0.1279)),
        (.curve, (0.5475, 0.1063), (0.5291, 0.1063)),
        (.line, (0.7039, 0.1063), (0.7039, 0.1063)),
        (.curve, (0.7168, 0.1171), (0.7168, 0.1063)),
        (.curve, (0.6996, 0.1311), (0.7168, 0.1268)),
        (.line, (0.6823, 0.1343), (0.6823, 0.1343)),
        (.curve, (0.6456, 0.1554), (0.6607, 0.1387)),
        (.curve, (0.6154, 0.2023), (0.6305, 0.1721)),
        (.line, (0.2929, 0.8765), (0.2929, 0.8765)),
        (.curve, (0.2826, 0.8906), (0.2886, 0.8873)),
        (.curve, (0.2724, 0.8938), (0.2767, 0.8938)),
    ]

    func path(in rect: CGRect) -> Path {
        func point(_ unit: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: rect.minX + unit.0 * rect.width, y: rect.minY + unit.1 * rect.height)
        }
        var path = Path()
        for (step, end, control) in Self.steps {
            switch step {
            case .move: path.move(to: point(end))
            case .line: path.addLine(to: point(end))
            case .curve: path.addQuadCurve(to: point(end), control: point(control))
            }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Card view

/// The card's two looks: warm ink (the app in dark) and warm paper (light).
/// Fixed sRGB values, not the app's dynamic colours, so an exported image
/// never depends on where it was rendered.
enum StatsShareTheme: Equatable {
    case ink
    case paper

    init(_ colorScheme: ColorScheme) {
        self = colorScheme == .dark ? .ink : .paper
    }

    private static func hex(_ value: UInt32, opacity: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: opacity)
    }

    var ground: Color { self == .ink ? Self.hex(0x161311) : Self.hex(0xFAF8F5) }
    var text: Color { self == .ink ? Self.hex(0xF5F2EF) : Self.hex(0x1D1A18) }
    var text2: Color { self == .ink ? Self.hex(0xC2BBB5) : Self.hex(0x56514D) }
    var text3: Color { self == .ink ? Self.hex(0x9C958F) : Self.hex(0x716B66) }
    var hairline: Color { self == .ink ? Color.white.opacity(0.10) : Self.hex(0x1D1A18, opacity: 0.11) }
    var tagFill: Color { self == .ink ? Color.white.opacity(0.07) : Self.hex(0x1D1A18, opacity: 0.05) }
    /// The mount line's lit top edge (`StatsShareCardView.keyline`).
    var keylineTop: Color { self == .ink ? Color.white.opacity(0.16) : Self.hex(0x1D1A18, opacity: 0.14) }
    var warm: Color { self == .ink ? VeloraBrand.apricot.color : VeloraBrand.apricotDeep.color }
    var sky: Color { self == .ink ? VeloraBrand.sky.color : VeloraBrand.skyDeep.color }
    var skyGlow: Double { self == .ink ? 0.26 : 0.16 }
    var warmGlow: Double { self == .ink ? 0.20 : 0.14 }
}

/// The card the renderer draws: the mark and the period, one serif hero
/// number closed by the apricot full stop, then the supporting numbers.
/// It draws ONLY `card.renderedStrings` content (fixed literals and numeric
/// aggregates).
///
///     ┌──────────────────────────────────────────────┐
///     │ [V.] Velora                    LAST 7 DAYS   │
///     │                                              │
///     │ 158.                                         │  serif hero
///     │ words per minute, spoken                     │
///     │ ──────────────────────────────────────────── │
///     │ 2,217     41 m      12          5 days       │
///     │ WORDS     SAVED     DICTATIONS  STREAK       │
///     │ Dictated on my Mac with Velora               │
///     └──────────────────────────────────────────────┘   600 × 315 pt
struct StatsShareCardView: View {
    let card: IntelligenceShareCard
    var theme = StatsShareTheme.ink

    /// 1200 × 630 px at 2×: the link-preview size chat apps and social
    /// sites show uncropped.
    static let size = CGSize(width: 600, height: 315)
    private static let inset: CGFloat = 30
    private static let heroSize: CGFloat = 88
    private static let metricSize: CGFloat = 25

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Spacer(minLength: 0)
            hero
            Spacer(minLength: 0)
            // The rule fades out toward the trailing edge, as a printed
            // rule under a headline does, instead of stopping square.
            Rectangle()
                .fill(LinearGradient(
                    stops: [
                        .init(color: theme.hairline, location: 0),
                        .init(color: theme.hairline, location: 0.55),
                        .init(color: theme.hairline.opacity(0), location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing))
                .frame(height: 1)
            metrics
                .padding(.top, 14)
            Text(IntelligenceShareCard.footer)
                .font(.system(size: 11))
                .foregroundStyle(theme.text3)
                .padding(.top, 14)
        }
        .padding(Self.inset)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(ground)
        .overlay(keyline)
    }

    /// A mount line just inside the edge: a 1 pt hairline at a 10 pt inset,
    /// brighter along the top like the app's cards, so the image reads as
    /// a finished print in a feed or a chat bubble rather than a crop of
    /// the window.
    private var keyline: some View {
        RoundedRectangle(cornerRadius: Self.keylineRadius, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [theme.keylineTop, theme.hairline.opacity(0.5)],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
            .padding(Self.keylineInset)
            .allowsHitTesting(false)
    }

    private static let keylineInset: CGFloat = 10
    private static let keylineRadius: CGFloat = 16

    private var header: some View {
        HStack(spacing: 9) {
            VeloraMark(side: 28)
            Text(IntelligenceShareCard.brand)
                .font(.system(size: 20, weight: .regular, design: .serif))
                .foregroundStyle(theme.text)
            Spacer(minLength: 0)
            Text(card.period.rawValue)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.1)
                .textCase(.uppercase)
                .foregroundStyle(theme.text2)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 12, style: .circular).fill(theme.tagFill))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .circular)
                        .strokeBorder(theme.hairline, lineWidth: 1))
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: -4) {
            (Text(card.hero.value).foregroundStyle(theme.text) + Text(".").foregroundStyle(theme.warm))
                .font(.system(size: Self.heroSize, weight: .regular, design: .serif))
                .monospacedDigit()
                .tracking(-1.5)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(card.hero.label)
                .font(.system(size: 15))
                .foregroundStyle(theme.text2)
        }
    }

    private var metrics: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(card.metrics, id: \.label) { metric in
                VStack(alignment: .leading, spacing: 3) {
                    Text(metric.value)
                        .font(.system(size: Self.metricSize, weight: .regular, design: .serif))
                        .monospacedDigit()
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Text(metric.label)
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.9)
                        .textCase(.uppercase)
                        .foregroundStyle(theme.text3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The window's own ground: sky from the top-left, apricot from the
    /// bottom-right (`WindowGlow`), a little stronger so it survives a
    /// thumbnail.
    private var ground: some View {
        let reach = Self.size.width * 0.72
        return ZStack {
            theme.ground
            RadialGradient(
                colors: [theme.sky.opacity(theme.skyGlow), .clear],
                center: .topLeading, startRadius: 0, endRadius: reach)
            RadialGradient(
                colors: [theme.warm.opacity(theme.warmGlow), .clear],
                center: .bottomTrailing, startRadius: 0, endRadius: reach)
        }
    }
}

// MARK: - Rendering and export

/// One renderer shared by Copy, Save, Share, the snapshot harness and the
/// selftest, so the test exercises the actual card view rather than only its
/// strings.
enum IntelligenceShareCardRenderer {
    enum RenderError: Error {
        case failed
    }

    @MainActor
    static func image(
        for card: IntelligenceShareCard, theme: StatsShareTheme = .ink, scale: CGFloat = 2
    ) -> NSImage? {
        guard let cgImage = cgImage(for: card, theme: theme, scale: scale) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: StatsShareCardView.size)
    }

    /// The card as PNG bytes at 2×.
    @MainActor
    static func pngData(for card: IntelligenceShareCard, theme: StatsShareTheme = .ink) throws -> Data {
        guard let cgImage = cgImage(for: card, theme: theme, scale: 2),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        else {
            throw RenderError.failed
        }
        return png
    }

    @MainActor
    private static func cgImage(
        for card: IntelligenceShareCard, theme: StatsShareTheme, scale: CGFloat
    ) -> CGImage? {
        let renderer = ImageRenderer(content: StatsShareCardView(card: card, theme: theme))
        renderer.scale = scale
        return renderer.cgImage
    }
}

/// The share sheet's item. The card renders only when the sheet asks for
/// it, so a range switch never pays for an image nobody shared.
struct StatsShareImage: Transferable {
    let card: IntelligenceShareCard
    var theme = StatsShareTheme.ink

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { item in
            try await MainActor.run {
                try IntelligenceShareCardRenderer.pngData(for: item.card, theme: item.theme)
            }
        }
    }
}

/// Copy Image and Save PNG….
enum StatsShareExport {
    /// Puts the card on the pasteboard as PNG (and TIFF, for apps that only
    /// paste that). False when the card could not render.
    @MainActor
    static func copy(
        _ card: IntelligenceShareCard, theme: StatsShareTheme, to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let png = try? IntelligenceShareCardRenderer.pngData(for: card, theme: theme) else {
            return false
        }
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        if let tiff = NSImage(data: png)?.tiffRepresentation {
            pasteboard.setData(tiff, forType: .tiff)
        }
        return true
    }

    /// Asks where to save the card and writes it there. Returns what went
    /// wrong, nil when it saved or the user cancelled.
    @MainActor
    static func save(_ card: IntelligenceShareCard, theme: StatsShareTheme, fileName: String) -> String? {
        let panel = NSSavePanel()
        panel.title = L10n.text("Save Stats Image")
        panel.nameFieldStringValue = fileName
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }
        do {
            try IntelligenceShareCardRenderer.pngData(for: card, theme: theme).write(to: url, options: .atomic)
            return nil
        } catch {
            return "Velora could not save the image there."
        }
    }
}
