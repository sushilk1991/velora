import AppKit
import Charts
import SwiftUI

// The Stats sheet's cards and Swift Charts views. The data maths lives in
// StatsSheet.swift (selftested); these views only draw it.

// MARK: - Snapshot rasterising

/// Set by the offscreen snapshot renderer. `NSView.cacheDisplay`, its
/// capture path, drops Swift Charts axes and gridlines, so with this set
/// every chart renders through `ImageRenderer` at its laid-out size and
/// the pane shows the bitmap instead.
enum StatsSnapshot {
    static var rasterizesCharts = false
}

/// A chart at a fixed height that rasterises itself under
/// `StatsSnapshot.rasterizesCharts` and draws live otherwise.
struct StatsChartBox<Content: View>: View {
    let height: CGFloat
    @ViewBuilder var content: Content

    @Environment(\.colorScheme) private var colorScheme

    private static var scale: CGFloat { 2 }

    var body: some View {
        if StatsSnapshot.rasterizesCharts {
            GeometryReader { geometry in
                if let image = rasterized(width: geometry.size.width) {
                    Image(decorative: image, scale: Self.scale)
                }
            }
            .frame(height: height)
        } else {
            content.frame(height: height)
        }
    }

    /// The chart as a bitmap at `width` × `height`; nil before layout.
    @MainActor
    private func rasterized(width: CGFloat) -> CGImage? {
        guard width > 0 else {
            return nil
        }
        let renderer = ImageRenderer(content: content
            .frame(width: width, height: height)
            .environment(\.colorScheme, colorScheme))
        renderer.scale = Self.scale
        return renderer.cgImage
    }
}

// MARK: - Cards and tiles

/// A chart in a grouped card, titled like every other card: the title and
/// an optional caption sit above it as the `GroupCard` header.
///
///     Words per day              Best day 30 Sep · 1,240 words
///     ┌───────────────────────────────────────────────────────┐
///     │ chart                                                 │
///     └───────────────────────────────────────────────────────┘
struct StatsChartCard<Content: View>: View {
    let title: String
    var caption: String?
    @ViewBuilder var content: Content

    private static var inset: CGFloat { 14 }

    var body: some View {
        GroupCard(header: title, headerCaption: caption) {
            content
                .padding(.horizontal, Self.inset)
                .padding(.vertical, VeloraSpacing.m)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// The Stats tiles in one row: equal columns, every tile as tall as the
/// tallest. Its ideal width is the widest tile's times the count, so the
/// sheet's `ViewThatFits` picks this row only when an equal share holds every
/// tile's text. An HStack reports the sum of ideals and then splits evenly.
///
///     ideal = count × widest + gaps       placed = equal columns
///     ┌ 90 ┐ ┌ 150 ┐ ┌ 120 ┐   →   ┌ 150 ┐┌ 150 ┐┌ 150 ┐
struct StatsTileRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else {
            return .zero
        }
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = proposed
        } else {
            let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
            width = widest * CGFloat(subviews.count) + gaps(subviews)
        }
        let column = columnWidth(width, subviews)
        let height = subviews
            .map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }
            .max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let column = columnWidth(bounds.width, subviews)
        for (index, subview) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index) * (column + spacing)
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                proposal: ProposedViewSize(width: column, height: bounds.height))
        }
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        spacing * CGFloat(max(0, subviews.count - 1))
    }

    private func columnWidth(_ width: CGFloat, _ subviews: Subviews) -> CGFloat {
        guard !subviews.isEmpty else {
            return 0
        }
        return max(0, (width - gaps(subviews)) / CGFloat(subviews.count))
    }
}

/// A hero metric: label, value, a context line and a trend, on the
/// GroupCard fill. The app's one metric tile (DESIGN.md §7).
///
///     ┌───────────────────────┐
///     │ Words                 │  12 pt secondary
///     │ 32,739                │  26 pt bold, tabular
///     │ ↑ 9% vs previous 30…  │  caption
///     │ ╱╲__╱╲_╱‾╲            │  30 pt sparkline, or ● ● ○ ● day dots
///     └───────────────────────┘
struct StatTile<Caption: View>: View {
    let label: String
    let value: String
    var emphasis: StatEmphasis = .plain
    /// Bucket values for the sparkline; fewer than 2 leaves the space blank.
    var trend: [Double] = []
    @ViewBuilder var caption: Caption

    private var valueStyle: AnyShapeStyle {
        switch emphasis {
        case .plain: return AnyShapeStyle(.primary)
        case .accent: return AnyShapeStyle(VeloraBrand.accent)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(VeloraPanel.ink2)
                .lineLimit(1)
            Text(value)
                .font(VeloraFont.serif(28))
                .monospacedDigit()
                .foregroundStyle(valueStyle)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            caption
            // Zero ideal width: a tile's ideal width is its text, which is
            // what the Stats row measures to pick four across or 2 × 2.
            trendView
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
                .padding(.top, VeloraSpacing.xs)
        }
        .padding(VeloraSpacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The same card surface as the GroupCards below the tiles.
        .veloraCard()
        .accessibilityElement(children: .combine)
    }

    private var trendView: some View {
        StatsSparkline(series: trend)
    }
}

/// A quiet line in place of a chart with nothing to draw.
struct StatsEmptyNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Charts

/// Shared chart tokens: the gridline and axis font.
private enum StatsChartStyle {
    static let grid = VeloraPanel.hairline
    static let axisFont = Font.system(size: 10)
    /// Height of a tile's sparkline.
    static let trendHeight: CGFloat = 30
}

/// A tile's sparkline: an accent line over a fading area, no axes.
private struct StatsSparkline: View {
    let series: [Double]

    private static let height = StatsChartStyle.trendHeight
    private static let lineWidth: CGFloat = 1.5
    private static let areaOpacity = 0.25

    var body: some View {
        if series.count < 2 {
            Color.clear.frame(height: Self.height)
        } else {
            StatsChartBox(height: Self.height) {
                Chart(Array(series.enumerated()), id: \.offset) { index, value in
                    AreaMark(x: .value("Bucket", index), y: .value("Value", value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(.linearGradient(
                            colors: [VeloraBrand.accent.opacity(Self.areaOpacity), VeloraBrand.accent.opacity(0)],
                            startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Bucket", index), y: .value("Value", value))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: Self.lineWidth))
                        .foregroundStyle(VeloraBrand.accent)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartYScale(domain: 0...max(series.max() ?? 0, 1))
            }
        }
    }
}

/// Words per bucket with a dashed average rule, keyed above the plot;
/// trailing y axis.
///
///     - - Average 1,040
///     ▂▃▅▂▇▃▁▅▆▂▃▅▂▇▃▁▅▆▂▃▅▂▇▃▁▅▆▂▃█   190 pt
///     - - - - - - - - - - - - - - - -
///     Aug 10    Aug 17    Aug 25    Sep 1
struct StatsWordsChart: View {
    let bars: [StatsBar]
    let range: StatsRange

    private static let height: CGFloat = 190
    private static let radius: CGFloat = 3
    private static let yTicks = 4
    private static let hoursPerTick = 6
    private static let daysPerTick = 7
    private static let monthTicks = 6
    private static let dash: [CGFloat] = [3, 3]
    /// Length of the dashed swatch in the Average key.
    private static let keySwatchWidth: CGFloat = 14
    /// Room above the plot for the top y label, which centres on the top
    /// grid line and would otherwise clip ("1,000" losing its top half).
    private static let topInset: CGFloat = 8

    var body: some View {
        let average = StatsSeries.average(bars)
        StatsChartBox(height: Self.height) {
            // The rule's label is a key above the plot: on the rule, an
            // opaque plate hid the tops of bars near the average (review,
            // snapshot-confirmed). Charts shows no custom legend for an
            // unstyled series, so the key is a plain row. With no average
            // the row stays, invisible, so the plot keeps its height.
            VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                averageKey(average)
                    .opacity(average > 0 ? 1 : 0)
                    .accessibilityHidden(average <= 0)
                Chart {
                    ForEach(bars) { bar in
                        BarMark(x: .value("Date", bar.date, unit: unit), y: .value("Words", bar.words))
                            .foregroundStyle(VeloraBrand.accent)
                            .cornerRadius(Self.radius)
                    }
                    if average > 0 {
                        RuleMark(y: .value("Average", average))
                            .foregroundStyle(Color.secondary)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: Self.dash))
                    }
                }
                .chartXAxis {
                    AxisMarks(values: xTicks) { _ in
                        AxisGridLine().foregroundStyle(StatsChartStyle.grid)
                        AxisValueLabel(format: xFormat)
                    }
                }
                // Room for the last tick's label ("20 Dec") past the final bar.
                .chartXScale(range: .plotDimension(endPadding: Self.lastLabelRoom))
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: Self.yTicks)) { _ in
                        AxisGridLine().foregroundStyle(StatsChartStyle.grid)
                        AxisValueLabel()
                    }
                }
                .padding(.top, Self.topInset)
            }
        }
    }

    /// A short dash in the rule's style, then "Average 1,040".
    private func averageKey(_ average: Double) -> some View {
        HStack(spacing: VeloraSpacing.xs) {
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: Self.keySwatchWidth, y: 0))
            }
            .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: Self.dash))
            .frame(width: Self.keySwatchWidth, height: 1)
            Text("Average \(HistoryJournal.grouped(Int(average.rounded())))")
                .font(StatsChartStyle.axisFont)
                .foregroundStyle(.secondary)
        }
    }

    private var unit: Calendar.Component {
        switch range {
        case .today: return .hour
        case .sevenDays, .thirtyDays: return .day
        case .allTime: return .month
        }
    }

    private static let lastLabelRoom: CGFloat = 22

    private var xTicks: AxisMarkValues {
        switch range {
        case .today: return .stride(by: .hour, count: Self.hoursPerTick)
        case .sevenDays: return .stride(by: .day)
        case .thirtyDays: return .stride(by: .day, count: Self.daysPerTick)
        case .allTime: return .stride(by: .month, count: max(1, bars.count / Self.monthTicks))
        }
    }

    private var xFormat: Date.FormatStyle {
        switch range {
        case .today: return .dateTime.hour()
        case .sevenDays: return .dateTime.weekday(.abbreviated)
        case .thirtyDays: return .dateTime.month(.abbreviated).day()
        case .allTime: return .dateTime.month(.abbreviated).year(.twoDigits)
        }
    }
}
