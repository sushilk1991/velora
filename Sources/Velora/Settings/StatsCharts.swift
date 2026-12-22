import AppKit
import Charts
import SwiftUI

// The Stats pane's cards, tiles and charts. The data maths lives in
// StatsModel.swift (selftested); these views only draw it.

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

    var body: some View {
        GroupCard(header: title, headerCaption: caption) {
            content
                .padding(.horizontal, VeloraSpacing.cardInset)
                .padding(.top, VeloraSpacing.m)
                .padding(.bottom, VeloraSpacing.cardInset)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// What a tile draws under its caption. Both fill the same 30 pt, so a
/// row of tiles keeps one height and weight.
enum StatTileTrend {
    /// Sparkline of bucket values; fewer than 2 leaves the space blank.
    case series([Double])
    /// One dot per day, oldest first; the trailing `streak` active days
    /// draw in the warm accent.
    case days([Bool], streak: Int = 0)
}

/// The Stats tiles in one row: equal columns, every tile as tall as the
/// tallest. Its ideal width is the widest tile's times the count, so the
/// pane's `ViewThatFits` picks this row only when an equal share holds every
/// tile's text. An HStack reports the sum of ideals and then splits evenly,
/// which truncated "at 40 wpm typing · Change…" in a narrow window.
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

/// A hero metric: label, value, a context line and a trend, on the card
/// surface. The app's one metric tile (DESIGN.md §7).
///
///     ┌───────────────────────┐
///     │ Words                 │  12 pt secondary ink
///     │ 32,739                │  28 pt serif, tabular
///     │ ↑ 9% vs previous 30…  │  caption
///     │ ╱╲__╱╲_╱‾╲            │  30 pt sparkline, or ● ● ○ ● day dots
///     └───────────────────────┘
struct StatTile<Caption: View>: View {
    let label: String
    let value: String
    var emphasis: StatEmphasis = .plain
    var trend: StatTileTrend = .series([])
    @ViewBuilder var caption: Caption

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
            // A new range rolls each digit to its new value.
            Text(value)
                .font(VeloraFont.serif(28))
                .monospacedDigit()
                .foregroundStyle(valueStyle)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
                .animation(VeloraMotion.unlessReduced(VeloraMotion.springSlow, reduceMotion), value: value)
            caption
            // Zero ideal width: a tile's ideal width is its text, which is
            // what the Stats row measures to pick four across or 2 × 2.
            trendView
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
                .padding(.top, VeloraSpacing.xs)
        }
        .padding(VeloraSpacing.cardInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The same card surface as the GroupCards below the tiles.
        .veloraCard()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var trendView: some View {
        switch trend {
        case .series(let values):
            StatsSparkline(series: values)
        case .days(let days, let streak):
            StatsDayStrip(days: days, streak: streak)
        }
    }
}

/// The small plate a chart shows over the mark under the pointer: what
/// the mark is in secondary ink over its value, on the card fill with a
/// hairline and a soft lift.
///
///     ╭────────────╮
///     │ Wed 16 Dec │
///     │ 828 words  │
///     ╰────────────╯
struct StatsCallout: View {
    let title: String
    let value: String

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(VeloraPanel.ink2)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, VeloraSpacing.s)
        .padding(.vertical, 5)
        .background(
            Self.shape
                .fill(VeloraPanel.card)
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2))
        .overlay(Self.shape.strokeBorder(VeloraPanel.hairlineStrong, lineWidth: 0.5))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A clear layer over a chart that reports the pointer in the plot area's
/// coordinates (what `ChartProxy.value(at:)` reads) as it moves, and nil
/// when it leaves.
struct StatsHoverSurface: View {
    let proxy: ChartProxy
    let onHover: (CGPoint?) -> Void

    var body: some View {
        GeometryReader { geometry in
            let plot = proxy.plotFrame.map { geometry[$0] } ?? CGRect(origin: .zero, size: geometry.size)
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let location) where plot.contains(location):
                        onHover(CGPoint(x: location.x - plot.minX, y: location.y - plot.minY))
                    case .active, .ended:
                        onHover(nil)
                    }
                }
        }
    }
}

/// A quiet line in place of a chart with nothing to draw.
struct StatsEmptyNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Charts

/// Shared chart tokens: the empty-cell well, the gridline, the axis font.
private enum StatsChartStyle {
    static let well = Color.primary.opacity(0.06)
    static let grid = VeloraPanel.hairline
    static let axisFont = Font.system(size: 10)
    /// Height of a tile's sparkline or day strip.
    static let trendHeight: CGFloat = 30
}

/// A tile's sparkline: an accent line over a fading area, no axes.
private struct StatsSparkline: View {
    let series: [Double]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                .animation(VeloraMotion.unlessReduced(VeloraMotion.springSlow, reduceMotion), value: series)
            }
        }
    }
}

/// A tile's day strip: accent dots for active days, a faint well for idle
/// ones, spread across the tile. More than `perRow` days wrap into a second
/// row so 30 days keep dots as large as a week's. Plain shapes, so it draws
/// the same live and in `--snapshot`.
///
///     ●   ●   ●   ●   ○   ○   ●              7 days, one row
///     ● ● ● ○ ● ● ● ○ ○ ● ● ● ● ○ ●          30 days, two rows of 15,
///     ● ● ● ○ ● ● ● ○ ● ● ● ● ○ ● ●          oldest top left, today last
private struct StatsDayStrip: View {
    let days: [Bool]
    var streak: Int = 0

    private static let height = StatsChartStyle.trendHeight
    private static let perRow = 15
    private static let maxDot: CGFloat = 8
    private static let rowGap: CGFloat = 5
    /// Share of each day's slot the dot fills; the rest is the gap.
    private static let dotShare: CGFloat = 0.7
    private static let idleOpacity = 0.14

    /// Indices belonging to the live streak (trailing run ending on today or
    /// yesterday when today hasn't started yet).
    private var streakIndices: Set<Int> {
        guard streak > 0, !days.isEmpty else { return [] }
        guard let lastActive = days.lastIndex(of: true), lastActive >= days.count - 2 else {
            return []
        }
        var result: Set<Int> = []
        var idx = lastActive
        while idx >= 0 && days[idx] && result.count < streak {
            result.insert(idx)
            idx -= 1
        }
        return result
    }

    var body: some View {
        let highlighted = streakIndices
        let rows = stride(from: 0, to: days.count, by: Self.perRow).map { start in
            (start, Array(days[start..<min(start + Self.perRow, days.count)]))
        }
        let columns = min(days.count, Self.perRow)
        GeometryReader { geometry in
            let slot = geometry.size.width / CGFloat(max(columns, 1))
            let side = min(Self.maxDot, slot * Self.dotShare)
            VStack(spacing: Self.rowGap) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, entry in
                    let (baseIndex, row) = entry
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { offset, active in
                            let globalIndex = baseIndex + offset
                            let color: Color = if !active {
                                Color.primary.opacity(Self.idleOpacity)
                            } else if highlighted.contains(globalIndex) {
                                VeloraBrand.warm
                            } else {
                                VeloraBrand.accent
                            }
                            Circle()
                                .fill(color)
                                .frame(width: side, height: side)
                                .frame(width: slot)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The bucket under the pointer, if any: it stays lit while the rest
    /// dim, and a callout above the plot reads its date and words.
    @State private var hoveredDate: Date?

    private var hoveredBar: StatsBar? {
        hoveredDate.flatMap(bar(at:))
    }

    /// The bar whose bucket holds `date`.
    private func bar(at date: Date) -> StatsBar? {
        bars.first { Calendar.current.isDate($0.date, equalTo: date, toGranularity: unit) }
    }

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
                let lit = hoveredBar
                Chart {
                    ForEach(bars) { bar in
                        BarMark(x: .value("Date", bar.date, unit: unit), y: .value("Words", bar.words))
                            .foregroundStyle(VeloraBrand.accent.opacity(lit == nil || lit == bar ? 1 : Self.dimmed))
                            .cornerRadius(Self.radius)
                    }
                    if average > 0 {
                        RuleMark(y: .value("Average", average))
                            .foregroundStyle(Color.secondary)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: Self.dash))
                    }
                    if let lit {
                        RuleMark(x: .value("Date", lit.date, unit: unit))
                            .foregroundStyle(Color.clear)
                            .annotation(
                                position: .top, spacing: 0,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                            ) {
                                StatsCallout(
                                    title: lit.date.formatted(calloutFormat),
                                    value: HistoryJournal.plural(lit.words, "word"))
                            }
                    }
                }
                .chartOverlay { proxy in
                    StatsHoverSurface(proxy: proxy) { location in
                        // Snap to the bucket, so moving within one bar
                        // changes nothing.
                        let date = location.flatMap { proxy.value(atX: $0.x, as: Date.self) }
                        let bucket = date.flatMap(bar(at:))?.date
                        if bucket != hoveredDate { hoveredDate = bucket }
                    }
                }
                .animation(VeloraMotion.unlessReduced(VeloraMotion.springSlow, reduceMotion), value: bars)
                .animation(VeloraMotion.quick, value: lit?.date)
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

    /// Bars beside the hovered one fade to this.
    private static let dimmed = 0.38

    /// "2 PM", "Wed 16 Dec" or "Dec 2026", by the bucket's size.
    private var calloutFormat: Date.FormatStyle {
        switch range {
        case .today: return .dateTime.hour()
        case .sevenDays, .thirtyDays: return .dateTime.weekday(.abbreviated).day().month(.abbreviated)
        case .allTime: return .dateTime.month(.abbreviated).year()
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

/// Words per weekday × hour: rows in the locale's weekday order, darker
/// accent for busier hours (square-root scaled so one heavy hour doesn't
/// wash the rest out).
///
///          12 AM   6 AM   12 PM   6 PM
///     Mon  · · · · ▂ ▅ ▇ ▅ ▃ ▂ · ·
///     Tue  · · · · ▃ ▇ █ ▅ ▂ · · ·
struct StatsHourHeatmap: View {
    let cells: [HistoryStore.WeekdayHourSample]

    /// The cell under the pointer (row, hour): lit full strength, with a
    /// callout naming its weekday, hour and words.
    @State private var hovered: Slot.Key?

    private struct Slot: Identifiable {
        struct Key: Equatable {
            let row: Int
            let hour: Int
        }

        let row: Int
        let hour: Int
        let words: Int
        var id: Int { row * StatsRangeDetail.hoursPerDay + hour }
        var key: Key { Key(row: row, hour: hour) }
    }

    private static let height: CGFloat = 170
    private static let hourTicks = [0, 6, 12, 18, 24]
    /// Gap between cells, in axis units.
    private static let inset = 0.06
    private static let floorOpacity = 0.18
    private static let radius: CGFloat = 2

    var body: some View {
        let calendar = Calendar.current
        let order = StatsWeekdays.order(calendar: calendar)
        let slots = Self.slots(cells, order: order)
        let peak = Double(max(slots.map(\.words).max() ?? 0, 1))
        let lit = hovered.flatMap { key in slots.first { $0.key == key } }
        StatsChartBox(height: Self.height) {
            Chart {
                ForEach(slots) { slot in
                    RectangleMark(
                        xStart: .value("Hour", Double(slot.hour) + Self.inset),
                        xEnd: .value("Hour", Double(slot.hour + 1) - Self.inset),
                        yStart: .value("Day", Double(slot.row) + Self.inset),
                        yEnd: .value("Day", Double(slot.row + 1) - Self.inset))
                        .foregroundStyle(fill(slot.words, peak: peak, lit: slot.key == hovered))
                        .cornerRadius(Self.radius)
                }
                if let lit {
                    PointMark(
                        x: .value("Hour", Double(lit.hour) + 0.5),
                        y: .value("Day", Double(lit.row)))
                        .symbolSize(0)
                        .annotation(
                            position: .top, spacing: 2,
                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                        ) {
                            StatsCallout(
                                title: "\(StatsWeekdays.symbol(order[min(max(lit.row, 0), order.count - 1)], calendar: calendar)) \(hourLabel(lit.hour, calendar: calendar))",
                                value: HistoryJournal.plural(lit.words, "word"))
                        }
                }
            }
            .chartOverlay { proxy in
                StatsHoverSurface(proxy: proxy) { location in
                    guard let location,
                          let (x, y) = proxy.value(at: location, as: (Double, Double).self),
                          x >= 0, y >= 0
                    else {
                        hovered = nil
                        return
                    }
                    let key = Slot.Key(
                        row: min(Int(y), StatsWeekdays.count - 1),
                        hour: min(Int(x), StatsRangeDetail.hoursPerDay - 1))
                    if key != hovered { hovered = key }
                }
            }
            .animation(VeloraMotion.quick, value: hovered)
            .chartXScale(domain: 0.0...Double(StatsRangeDetail.hoursPerDay))
            .chartYScale(domain: [Double(StatsWeekdays.count), 0.0])
            .chartXAxis {
                AxisMarks(values: Self.hourTicks.map(Double.init)) { value in
                    AxisValueLabel(centered: false) {
                        Text(hourLabel(Int(value.as(Double.self) ?? 0), calendar: calendar))
                            .font(StatsChartStyle.axisFont)
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: (0..<StatsWeekdays.count).map { Double($0) + 0.5 }) { value in
                    AxisValueLabel {
                        let row = Int(value.as(Double.self) ?? 0)
                        Text(StatsWeekdays.symbol(order[min(max(row, 0), order.count - 1)], calendar: calendar))
                            .font(StatsChartStyle.axisFont)
                    }
                }
            }
        }
    }

    /// Every weekday × hour, empty cells included, rows in display order.
    private static func slots(_ cells: [HistoryStore.WeekdayHourSample], order: [Int]) -> [Slot] {
        var words: [Int: Int] = [:]
        for cell in cells {
            words[cell.weekday * StatsRangeDetail.hoursPerDay + cell.hour, default: 0] += cell.words
        }
        return order.enumerated().flatMap { row, weekday in
            (0..<StatsRangeDetail.hoursPerDay).map { hour in
                Slot(row: row, hour: hour, words: words[weekday * StatsRangeDetail.hoursPerDay + hour] ?? 0)
            }
        }
    }

    private func fill(_ words: Int, peak: Double, lit: Bool = false) -> Color {
        guard words > 0 else {
            return lit ? Color.primary.opacity(0.16) : StatsChartStyle.well
        }
        if lit {
            return VeloraBrand.accent
        }
        return VeloraBrand.accent.opacity(Self.floorOpacity + (1 - Self.floorOpacity) * (Double(words) / peak).squareRoot())
    }

    /// "6 AM" or "06" per the locale's hour cycle. The hour is set on a
    /// fixed day (1 Jan 2001) that no time zone shifts clocks on, so a DST
    /// day can't turn 1 into "2 AM".
    private func hourLabel(_ hour: Int, calendar: Calendar) -> String {
        let reference = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        let date = calendar.date(
            bySettingHour: hour % StatsRangeDetail.hoursPerDay, minute: 0, second: 0, of: reference) ?? reference
        return date.formatted(.dateTime.hour())
    }
}

/// Top apps: one row per app with its real icon (a monogram tile when the
/// app isn't installed), its words and share, over a bar scaled to the top
/// app. Plain rows, not a Chart, so every row is the same height.
///
///     [■] Messages             1,240 words · 41%
///         ████████████████████░░░░░░░░░░░░░░░░
///     [■] Notes                  620 words · 20%
///         ██████████░░░░░░░░░░░░░░░░░░░░░░░░░░
struct StatsTopAppsChart: View {
    let shares: [StatsAppShare]
    /// App name → bundle id, for the icons.
    let bundles: [String: String]

    private static let iconSide: CGFloat = 22
    private static let barHeight: CGFloat = 5
    private static let rowSpacing: CGFloat = 13

    var body: some View {
        let top = shares.map(\.words).max() ?? 0
        VStack(spacing: Self.rowSpacing) {
            ForEach(shares, id: \.name) { share in
                row(share, fraction: top > 0 ? CGFloat(share.words) / CGFloat(top) : 0)
            }
        }
    }

    private func row(_ share: StatsAppShare, fraction: CGFloat) -> some View {
        HStack(alignment: .center, spacing: VeloraSpacing.s + 2) {
            AppIconView(bundleID: bundles[share.name], appName: share.name, side: Self.iconSide)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                    Text(share.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: VeloraSpacing.xs)
                    Text("\(HistoryJournal.plural(share.words, "word")) · \(share.percent)%")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeloraPanel.ink2)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                StatsShareBar(fraction: fraction, color: VeloraBrand.accent, height: Self.barHeight)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(share.name)
        .accessibilityValue("\(HistoryJournal.plural(share.words, "word")), \(share.percent)%")
    }
}

/// A share drawn as a filled run on a quiet track.
private struct StatsShareBar: View {
    let fraction: CGFloat
    let color: Color
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(StatsChartStyle.well)
                Capsule()
                    .fill(color)
                    .frame(width: max(geometry.size.width * min(max(fraction, 0), 1), height))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Speed: how long a dictation takes from stop to text. Adaptive bins fitted
/// to the 95th percentile, a solid median rule and a dashed 95th-percentile
/// rule, then the average split between speech and cleanup.
///
///     ▂▅█▆▃▂▁ ·        histogram, | median, ¦ 95%
///     ██████████▓▓▓▓   speech vs cleanup
///     ● Speech 0.7 s  ● Cleanup 0.4 s
struct StatsLatencyChart: View {
    let distribution: StatsLatency.AdaptiveDistribution
    let medianMs: Int
    let slowMs: Int
    var averageSpeechMs: Int?
    var averageCleanupMs: Int?

    private static let height: CGFloat = 112
    private static let overflowOpacity = 0.45
    private static let dash: [CGFloat] = [3, 3]
    private static let radius: CGFloat = 3

    private var tickSeconds: [Double] {
        let overflow = distribution.overflowSeconds
        let step = overflow <= 2.0 ? 0.5 : (overflow <= 4.0 ? 1.0 : 2.0)
        var ticks: [Double] = []
        var value = 0.0
        while value <= overflow + 0.001 {
            ticks.append(value)
            value += step
        }
        return ticks
    }

    var body: some View {
        let cap = distribution.overflowSeconds
        let binGap = Double(distribution.stepMs) / 1000.0 * 0.08
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            StatsChartBox(height: Self.height) {
                Chart {
                    ForEach(distribution.bins) { bin in
                        RectangleMark(
                            xStart: .value("From", bin.startSeconds + binGap),
                            xEnd: .value("To", bin.endSeconds - binGap),
                            yStart: .value("Zero", 0),
                            yEnd: .value("Dictations", bin.count))
                            .foregroundStyle(VeloraBrand.accent.opacity(bin.isOverflow ? Self.overflowOpacity : 1))
                            .cornerRadius(Self.radius)
                    }
                    RuleMark(x: .value("Median", min(Double(medianMs) / 1000, cap)))
                        .foregroundStyle(Color.primary.opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    RuleMark(x: .value("95th percentile", min(Double(slowMs) / 1000, cap)))
                        .foregroundStyle(Color.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: Self.dash))
                }
                .chartXScale(domain: 0.0...distribution.maxSeconds)
                .chartXAxis {
                    AxisMarks(values: tickSeconds) { value in
                        AxisValueLabel {
                            let seconds = value.as(Double.self) ?? 0
                            Text(tickLabel(seconds, overflow: cap))
                                .font(StatsChartStyle.axisFont)
                        }
                    }
                }
                .chartYAxis(.hidden)
            }
            stageBreakdown
        }
    }

    @ViewBuilder
    private var stageBreakdown: some View {
        let speech = averageSpeechMs ?? 0
        let cleanup = averageCleanupMs ?? 0
        let total = speech + cleanup
        if total > 0 {
            let speechFraction = CGFloat(speech) / CGFloat(total)
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    let w = geo.size.width
                    HStack(spacing: 2) {
                        if speech > 0 {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(VeloraBrand.accent)
                                .frame(width: max(6, w * speechFraction - (cleanup > 0 ? 1 : 0)))
                        }
                        if cleanup > 0 {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(VeloraBrand.warm)
                        }
                    }
                }
                .frame(height: 6)
                HStack(spacing: VeloraSpacing.m) {
                    if speech > 0 {
                        stageLegend(color: VeloraBrand.accent, label: "Speech \(HistoryJournal.latency(ms: speech))")
                    }
                    if cleanup > 0 {
                        stageLegend(color: VeloraBrand.warm, label: "Cleanup \(HistoryJournal.latency(ms: cleanup))")
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func stageLegend(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(VeloraPanel.ink2)
                .monospacedDigit()
        }
    }

    private func tickLabel(_ seconds: Double, overflow: Double) -> String {
        let formatted = seconds.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(seconds)) s"
            : String(format: "%.1f s", seconds)
        return seconds >= overflow - 0.001 ? formatted + "+" : formatted
    }
}

/// Modes: one bar split by each mode's share of the words, in the mode's
/// own tile colour, then a row per mode. "Other" is neutral.
///
///     ████████████ ▓▓▓▓▓ ▒▒▒ ░░
///     ■ Default     1,240 words   60%
///     ■ Email         410 words   20%
struct StatsModesChart: View {
    let shares: [StatsAppShare]

    private static let barHeight: CGFloat = 10
    private static let segmentGap: CGFloat = 2
    private static let swatch: CGFloat = 9
    /// Fits "100%" at 11.5 pt.
    private static let percentWidth: CGFloat = 34

    /// A mode's colour: its tile colour, neutral for the folded tail.
    static func color(for name: String) -> Color {
        name == StatsModes.otherName ? VeloraPanel.ink3 : VeloraTileColor.mode(named: name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            bar
            VStack(alignment: .leading, spacing: 9) {
                ForEach(shares, id: \.name) { share in
                    HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(Self.color(for: share.name))
                            .frame(width: Self.swatch, height: Self.swatch)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
                        Text(share.name)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: VeloraSpacing.xs)
                        Text(HistoryJournal.plural(share.words, "word"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeloraPanel.ink2)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                        Text("\(share.percent)%")
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .frame(width: Self.percentWidth, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(share.name)
                    .accessibilityValue("\(HistoryJournal.plural(share.words, "word")), \(share.percent)%")
                }
            }
        }
    }

    /// The split bar. Every segment keeps at least its own height in width,
    /// so a 1 % mode still shows its colour.
    private var bar: some View {
        let total = CGFloat(max(shares.reduce(0) { $0 + $1.words }, 1))
        return GeometryReader { geometry in
            let gaps = Self.segmentGap * CGFloat(max(shares.count - 1, 0))
            let usable = max(geometry.size.width - gaps, 0)
            HStack(spacing: Self.segmentGap) {
                ForEach(shares, id: \.name) { share in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Self.color(for: share.name))
                        .frame(width: max(usable * CGFloat(share.words) / total, Self.barHeight * 0.6))
                }
            }
            .frame(width: geometry.size.width, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        }
        .frame(height: Self.barHeight)
        .accessibilityHidden(true)
    }
}

/// The last 12 weeks as weekday rows and week columns: square cells, darker
/// for busier days, the live streak in the warm accent. Month names run
/// along the top and every other weekday down the side.
///
///          Oct         Nov             Dec
///     Mon  ■ ■ □ ■ ■ ■ □ ■ ■ ■ ■ □ ■
///          ■ □ ■ ■ ■ ■ ■ ■ □ ■ ■ ■ ■
///     Wed  ■ ■ ■ □ ■ ■ ■ ■ ■ ■ □ ■ ■
///                          Less □ ▒ ▓ █ More
struct StatsActivityCalendar: View {
    let cells: [StatsCalendarCell]
    var currentStreak: Int = 0

    static let cell: CGFloat = 13
    static let gap: CGFloat = 3
    private static let labelWidth: CGFloat = 28
    private static let monthRowHeight: CGFloat = 15
    private static let radius: CGFloat = 3
    /// Accent opacity per `StatsCalendar.level`, 1 through 4.
    private static let shades = [0.28, 0.5, 0.74, 1.0]

    private static var pitch: CGFloat { cell + gap }

    var body: some View {
        let calendar = Calendar.current
        let peak = cells.map(\.words).max() ?? 0
        let columns = (cells.map(\.column).max() ?? 0) + 1
        let streak = StatsCalendar.streakDates(cells, currentStreak: currentStreak)
        let order = StatsWeekdays.order(calendar: calendar)
        let gridWidth = CGFloat(columns) * Self.pitch - Self.gap
        let gridHeight = CGFloat(StatsWeekdays.count) * Self.pitch - Self.gap
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            VStack(alignment: .leading, spacing: 2) {
                ZStack(alignment: .topLeading) {
                    ForEach(StatsCalendar.monthLabels(cells, calendar: calendar), id: \.column) { label in
                        Text(label.text)
                            .font(StatsChartStyle.axisFont)
                            .foregroundStyle(VeloraPanel.ink3)
                            .fixedSize()
                            .offset(x: CGFloat(label.column) * Self.pitch)
                    }
                }
                .frame(width: gridWidth, height: Self.monthRowHeight, alignment: .topLeading)
                .padding(.leading, Self.labelWidth)
                HStack(alignment: .top, spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        // Every other row is named, as the rows are only 16 pt apart.
                        ForEach(Array(order.enumerated()), id: \.offset) { row, weekday in
                            if row % 2 == 0 {
                                Text(StatsWeekdays.symbol(weekday, calendar: calendar))
                                    .font(StatsChartStyle.axisFont)
                                    .foregroundStyle(VeloraPanel.ink3)
                                    .frame(height: Self.cell)
                                    .offset(y: CGFloat(row) * Self.pitch)
                            }
                        }
                    }
                    .frame(width: Self.labelWidth, height: gridHeight, alignment: .topLeading)
                    ZStack(alignment: .topLeading) {
                        ForEach(cells) { cell in
                            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                                .fill(fill(cell.words, peak: peak, inStreak: streak.contains(cell.date)))
                                .frame(width: Self.cell, height: Self.cell)
                                .offset(
                                    x: CGFloat(cell.column) * Self.pitch,
                                    y: CGFloat(cell.row) * Self.pitch)
                        }
                    }
                    .frame(width: gridWidth, height: gridHeight, alignment: .topLeading)
                }
            }
            legend
                .frame(width: Self.labelWidth + gridWidth, alignment: .trailing)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Activity over the last 12 weeks")
        .accessibilityValue(HistoryJournal.plural(cells.filter { $0.words > 0 }.count, "active day"))
    }

    private var legend: some View {
        HStack(spacing: VeloraSpacing.xs) {
            Text("Less")
                .font(StatsChartStyle.axisFont)
                .foregroundStyle(VeloraPanel.ink3)
            HStack(spacing: 2) {
                ForEach(0...StatsCalendar.levels, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(Self.shade(level: level, inStreak: false))
                        .frame(width: 10, height: 10)
                }
            }
            Text("More")
                .font(StatsChartStyle.axisFont)
                .foregroundStyle(VeloraPanel.ink3)
        }
    }

    private func fill(_ words: Int, peak: Int, inStreak: Bool) -> Color {
        Self.shade(level: StatsCalendar.level(words: words, peak: peak), inStreak: inStreak)
    }

    private static func shade(level: Int, inStreak: Bool) -> Color {
        guard level > 0 else {
            return StatsChartStyle.well
        }
        let opacity = shades[min(level, shades.count) - 1]
        return (inStreak ? VeloraBrand.warm : VeloraBrand.accent).opacity(opacity)
    }
}

/// One serif figure over its label: the Calendar and Accuracy & learning
/// cards' small numbers.
///
///     62
///     active days
struct StatsFigure: View {
    let value: String
    let label: String
    var symbol: String?
    var tint: Color?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint ?? VeloraPanel.ink2)
                }
                Text(value)
                    .font(VeloraFont.serif(22))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(VeloraPanel.ink2)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}
