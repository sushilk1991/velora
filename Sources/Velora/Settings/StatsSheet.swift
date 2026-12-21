import AppKit
import SwiftUI

// MARK: - Range

/// The Stats sheet's time windows. The day maths mirrors the store's SQL
/// windows (`daysBack` 0 / 6 / 29 / nil) so the headline number and the
/// per-range scan describe the same rows.
enum StatsRange: String, CaseIterable, Identifiable {
    case today, sevenDays, thirtyDays, allTime

    var id: String { rawValue }

    /// Segmented-control label, Title Case like a tab (DESIGN.md §5).
    var title: String {
        switch self {
        case .today: return "Today"
        case .sevenDays: return "7 Days"
        case .thirtyDays: return "30 Days"
        case .allTime: return "All Time"
        }
    }

    /// Tail of the headline: "14,860 words <suffix>".
    var headlineSuffix: String {
        switch self {
        case .today: return "today"
        case .sevenDays: return "in the last 7 days"
        case .thirtyDays: return "in the last 30 days"
        case .allTime: return "all time"
        }
    }

    /// Calendar days the window spans; nil = unbounded.
    var dayCount: Int? {
        switch self {
        case .today: return 1
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .allTime: return nil
        }
    }

    /// Inclusive start of the window (local midnight `dayCount - 1` days
    /// before `now`); nil for all time.
    ///
    ///     now = Tue 14:30, sevenDays → Wed (6 days earlier) 00:00
    func start(now: Date, calendar: Calendar = .current) -> Date? {
        guard let dayCount else { return nil }
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(dayCount - 1), to: today)
    }

    func stats(in insights: HistoryStore.Insights) -> HistoryStore.WindowStats {
        switch self {
        case .today: return insights.today
        case .sevenDays: return insights.week
        case .thirtyDays: return insights.month
        case .allTime: return insights.allTime
        }
    }

    /// The store's `daysBack` for this window (0 / 6 / 29); nil = all time.
    var daysBack: Int? {
        dayCount.map { $0 - 1 }
    }

    /// What a tile's delta is measured against; nil when there is no
    /// earlier window of the same length (all time).
    var comparisonLabel: String? {
        switch self {
        case .today: return "yesterday"
        case .sevenDays: return "previous 7 days"
        case .thirtyDays: return "previous 30 days"
        case .allTime: return nil
        }
    }

    /// The equal-length window just before this one; nil for all time.
    func previousStats(in insights: HistoryStore.Insights) -> HistoryStore.WindowStats? {
        switch self {
        case .today: return insights.yesterday
        case .sevenDays: return insights.previousWeek
        case .thirtyDays: return insights.previousMonth
        case .allTime: return nil
        }
    }

    /// "last 30 days", "all time": the tail of a chart caption.
    var windowPhrase: String {
        switch self {
        case .today: return "today"
        case .sevenDays: return "last 7 days"
        case .thirtyDays: return "last 30 days"
        case .allTime: return "all time"
        }
    }
}

// MARK: - Pure stats maths (selftested)

/// Headline and sub-line wording.
enum StatsHeadline {
    /// "14,860 words in the last 30 days" (no full stop — `SerifHeadline`
    /// draws it).
    static func words(_ words: Int, range: StatsRange) -> String {
        "\(HistoryJournal.plural(words, "word")) \(range.headlineSuffix)"
    }

    /// Least speech a pace is quoted from: under a minute, one quick
    /// sentence would set the number.
    static let minimumSpokenMs = 60_000
    /// Below this speaking : typing ratio the "× your typing speed" clause
    /// says nothing, so the sentence stops at the pace.
    static let multipleThreshold = 1.1

    /// "You speak at 125 wpm, 3.1× your typing speed" (no full stop,
    /// `SerifHeadline` draws it). Adds the one fact the tiles don't show;
    /// nil under a minute of speech.
    static func pace(words: Int, spokenMs: Int, typingWPM: Int) -> String? {
        guard spokenMs >= minimumSpokenMs, words > 0 else {
            return nil
        }

        let wpm = Double(words) / (Double(spokenMs) / 60_000)
        let sentence = "You speak at \(Int(wpm.rounded())) wpm"
        guard typingWPM > 0 else {
            return sentence
        }

        let ratio = wpm / Double(typingWPM)
        guard ratio >= multipleThreshold else {
            return sentence
        }
        return sentence + ", " + multiple(ratio) + " your typing speed"
    }

    /// "3.1×", or "3×" when the tenths round to a whole number.
    private static func multiple(_ ratio: Double) -> String {
        let tenths = Int((ratio * 10).rounded())
        let digits = tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
        return digits + "×"
    }
}

/// Number and duration formats shared by the tiles, headline and cards.
enum StatsFormat {
    /// "2 h 41 m", "41 m", "45 s".
    static func clock(ms: Int) -> String {
        let seconds = ms / 1000
        if seconds < 60 { return "\(seconds) s" }
        return clock(minutes: seconds / 60)
    }

    /// "2 h 41 m", "41 m", "2 h".
    static func clock(minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) m" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(rest) m"
    }

    /// "↑ 9% vs previous 30 days", "↓ 19% vs yesterday", "Same as
    /// yesterday". Nil for all time or when the earlier window is empty
    /// (a rise from nothing has no percentage).
    static func delta(_ current: Int, _ previous: Int, range: StatsRange) -> String? {
        guard let label = range.comparisonLabel, previous > 0 else {
            return nil
        }

        let percent = Int((Double(current - previous) / Double(previous) * 100).rounded())
        if percent == 0 {
            return "Same as \(label)"
        }
        let arrow = percent > 0 ? "↑" : "↓"
        return "\(arrow) \(abs(percent))% vs \(label)"
    }
}

/// Today's hour buckets, from the store's SQL summary
/// (`HistoryStore.hourSamples`): the only range detail the chart needs.
struct StatsRangeDetail: Equatable {
    static let hoursPerDay = 24

    var hourlyWords: [Int] = Array(repeating: 0, count: hoursPerDay)
    /// Dictations and speaking time per hour: today's tile sparklines.
    var hourlyCounts: [Int] = Array(repeating: 0, count: hoursPerDay)
    var hourlySpokenMs: [Int] = Array(repeating: 0, count: hoursPerDay)

    /// Lays the store's hour samples into 24 buckets.
    static func make(hours: [HistoryStore.HourSample]) -> StatsRangeDetail {
        var detail = StatsRangeDetail()
        for sample in hours where (0..<hoursPerDay).contains(sample.hour) {
            detail.hourlyWords[sample.hour] += sample.words
            detail.hourlyCounts[sample.hour] += sample.count
            detail.hourlySpokenMs[sample.hour] += sample.spokenMs
        }
        return detail
    }
}

/// One bar of the words chart: an hour, a day or a month.
struct StatsBar: Equatable, Identifiable {
    /// Start of the bucket; the chart's x value.
    let date: Date
    let label: String
    let words: Int
    var count = 0
    var spokenMs = 0

    var id: Date { date }
}

/// Builds the chart series per range: hours today, days for 7 / 30 days,
/// and months for all time (a bar per day of a year-long history would be
/// a hairline).
enum StatsSeries {
    /// Most months the all-time chart draws; older months drop off the left.
    static let maxMonths = 24

    static func bars(
        range: StatsRange, insights: HistoryStore.Insights, detail: StatsRangeDetail,
        now: Date = Date(), calendar: Calendar = .current
    ) -> [StatsBar] {
        switch range {
        case .today:
            return hourBars(detail: detail, now: now, calendar: calendar)
        case .sevenDays, .thirtyDays:
            return days(count: range.dayCount ?? 0, daily: insights.daily, now: now, calendar: calendar)
        case .allTime:
            return monthBars(monthly: insights.monthly, now: now, calendar: calendar)
        }
    }

    /// The bucket a range's bars stand for: "Words per <unit>".
    static func unit(for range: StatsRange) -> String {
        switch range {
        case .today: return "hour"
        case .sevenDays, .thirtyDays: return "day"
        case .allTime: return "month"
        }
    }

    /// The words card title. All time draws at most `maxMonths` bars, so a
    /// longer history says where the chart starts.
    ///
    ///     "Words per day"   "Words per month, last 24 months"
    static func title(
        range: StatsRange, insights: HistoryStore.Insights,
        now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        let base = "Words per \(unit(for: range))"
        guard range == .allTime, monthsSinceFirst(monthly: insights.monthly, now: now, calendar: calendar) > maxMonths else {
            return base
        }
        return "\(base), last \(maxMonths) months"
    }

    /// Mean words per bar, empty bars included (the chart's average rule).
    static func average(_ bars: [StatsBar]) -> Double {
        guard !bars.isEmpty else {
            return 0
        }
        return Double(bars.reduce(0) { $0 + $1.words }) / Double(bars.count)
    }

    /// "Best day Sep 30 · 1,240 words" (hour / month per range); nil when
    /// every bar is empty.
    static func bestCaption(bars: [StatsBar], range: StatsRange) -> String? {
        guard let best = bars.max(by: { $0.words < $1.words }), best.words > 0 else {
            return nil
        }
        return "Best \(unit(for: range)) \(best.label) · \(HistoryJournal.plural(best.words, "word"))"
    }

    /// The last `count` calendar days ending today, zero-filled.
    static func days(
        count: Int, daily: [HistoryStore.DaySample], now: Date, calendar: Calendar
    ) -> [StatsBar] {
        let byDay = Dictionary(daily.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        let today = calendar.startOfDay(for: now)
        let style = DayKeys.style(.dateTime.month(.abbreviated).day(), calendar)
        return (0..<count).reversed().map { offset in
            let date = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
            let sample = byDay[DayKeys.dayKey(date, calendar: calendar)]
            return StatsBar(
                date: date, label: date.formatted(style), words: sample?.words ?? 0,
                count: sample?.count ?? 0, spokenMs: sample?.spokenMs ?? 0)
        }
    }

    /// Calendar months from the first active month through this one,
    /// inclusive; 1 for an empty history (this month alone).
    private static func monthsSinceFirst(
        monthly: [HistoryStore.MonthSample], now: Date, calendar: Calendar
    ) -> Int {
        let gregorian = DayKeys.gregorian(calendar)
        guard let thisMonth = gregorian.dateInterval(of: .month, for: now)?.start,
              let first = monthly.first.flatMap({ DayKeys.date(monthKey: $0.month, calendar: calendar) })
        else {
            return 1
        }
        let span = gregorian.dateComponents([.month], from: first, to: thisMonth).month ?? 0
        return max(span, 0) + 1
    }

    /// Today's wall-clock hours, from the range summary. Each bar starts at
    /// its own local hour, matching SQLite's `%H` buckets; midnight + n
    /// hours drifts by one on DST days. An hour the clocks skip (spring
    /// forward) has no bar.
    ///
    ///     Europe/London, 29 Mar:  00  02  03 … 23   (23 bars, no 01)
    private static func hourBars(detail: StatsRangeDetail, now: Date, calendar: Calendar) -> [StatsBar] {
        let today = calendar.startOfDay(for: now)
        let style = DayKeys.style(.dateTime.hour(), calendar)
        var starts = Set<Date>()
        return (0..<StatsRangeDetail.hoursPerDay).compactMap { hour in
            // A skipped hour resolves to the next one; drop it rather than
            // draw two bars on one start.
            guard let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: today),
                  calendar.component(.hour, from: date) == hour,
                  starts.insert(date).inserted
            else {
                return nil
            }
            return StatsBar(
                date: date, label: date.formatted(style), words: detail.hourlyWords[hour],
                count: detail.hourlyCounts[hour], spokenMs: detail.hourlySpokenMs[hour])
        }
    }

    /// One bar per month from the first active month (at most `maxMonths`
    /// back) through this month, zero-filled. Month maths runs in the
    /// Gregorian calendar because the store's `yyyy-MM` keys are Gregorian.
    ///
    ///     monthly: 2026-06, 2026-09      now: Sep 2026
    ///     bars:    Jun  Jul  Aug  Sep    (Jul and Aug empty)
    private static func monthBars(
        monthly: [HistoryStore.MonthSample], now: Date, calendar: Calendar
    ) -> [StatsBar] {
        let gregorian = DayKeys.gregorian(calendar)
        guard let thisMonth = gregorian.dateInterval(of: .month, for: now)?.start else {
            return []
        }

        let byMonth = Dictionary(monthly.map { ($0.month, $0) }, uniquingKeysWith: { first, _ in first })
        let count = min(monthsSinceFirst(monthly: monthly, now: now, calendar: calendar), maxMonths)
        let style = DayKeys.style(.dateTime.month(.abbreviated).year(), calendar)
        return (0..<count).reversed().map { back in
            let date = gregorian.date(byAdding: .month, value: -back, to: thisMonth) ?? thisMonth
            let sample = byMonth[DayKeys.monthKey(date, calendar: calendar)]
            return StatsBar(
                date: date, label: date.formatted(style), words: sample?.words ?? 0,
                count: sample?.count ?? 0, spokenMs: sample?.spokenMs ?? 0)
        }
    }
}

// MARK: - View model

/// Backs History's stats strip and the Stats sheet. The strip needs one
/// small query (the last 7 days); the sheet's aggregates are full-table SQL
/// scans, so they load off the main thread when it opens.
final class StatsViewModel: ObservableObject {
    @Published private(set) var week = HistoryStore.WindowStats()
    @Published private(set) var weekLoaded = false
    @Published private(set) var insights = HistoryStore.Insights()
    @Published var range: StatsRange = .sevenDays {
        didSet {
            guard range != oldValue else { return }
            reloadDetail()
        }
    }
    @Published private(set) var detail = StatsRangeDetail()
    @Published private(set) var loaded = false
    @Published private(set) var typingWPM = AppConfig.shared.typingWPM

    private let history: HistoryStore
    /// A reload mid-scan must not let the older scan land.
    private var weekGeneration = 0
    private var generation = 0

    init(history: HistoryStore) {
        self.history = history
    }

    var stats: HistoryStore.WindowStats { range.stats(in: insights) }

    /// Set by the offscreen snapshot renderer, whose nested runloop never
    /// drains main-queue blocks: loads then run inline so the captured frame
    /// shows real numbers. The live app always loads in the background.
    static var loadsInline = false

    /// The strip's numbers.
    func reload() {
        typingWPM = AppConfig.shared.typingWPM
        if Self.loadsInline {
            week = history.weekStats()
            weekLoaded = true
            return
        }

        weekGeneration += 1
        let generation = weekGeneration
        let store = history
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fresh = store.weekStats()
            DispatchQueue.main.async {
                guard let self, self.weekGeneration == generation else { return }
                self.week = fresh
                self.weekLoaded = true
            }
        }
    }

    /// The sheet's aggregates and the current range's hour detail.
    func reloadFull() {
        if Self.loadsInline {
            insights = history.insights()
            detail = Self.loadDetail(store: history, range: range)
            typingWPM = AppConfig.shared.typingWPM
            loaded = true
            return
        }

        generation += 1
        let generation = generation
        let store = history
        let range = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fresh = store.insights()
            let detail = Self.loadDetail(store: store, range: range)
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.insights = fresh
                self.detail = detail
                self.typingWPM = AppConfig.shared.typingWPM
                self.loaded = true
            }
        }
    }

    private func reloadDetail() {
        generation += 1
        let generation = generation
        let store = history
        let range = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detail = Self.loadDetail(store: store, range: range)
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.detail = detail
            }
        }
    }

    private static func loadDetail(store: HistoryStore, range: StatsRange) -> StatsRangeDetail {
        StatsRangeDetail.make(hours: store.hourSamples(daysBack: range.daysBack))
    }
}

// MARK: - Strip

/// The strip's figures: words, speaking pace and time saved over the last
/// 7 days. Pure, so the selftest pins the wording.
enum StatsStripFigures {
    struct Figures: Equatable {
        let words: String
        /// "118 wpm", or "—" under a minute of speech.
        let pace: String
        let saved: String
    }

    static func make(week: HistoryStore.WindowStats, typingWPM: Int) -> Figures {
        let pace: String
        if week.spokenMs >= StatsHeadline.minimumSpokenMs, week.words > 0 {
            let wpm = Double(week.words) / (Double(week.spokenMs) / 60_000)
            pace = "\(Int(wpm.rounded())) wpm"
        } else {
            pace = "—"
        }
        return Figures(
            words: HistoryJournal.plural(week.words, "word"),
            pace: pace,
            saved: StatsFormat.clock(minutes: week.minutesSaved(typingWPM: typingWPM)) + " saved")
    }
}

/// One line above the journal: this week at a glance, opening the Stats
/// sheet.
///
///     This week   1,240 words · 118 wpm · 41 m saved                 Stats ›
struct StatsStrip: View {
    @ObservedObject var viewModel: StatsViewModel
    let open: () -> Void

    @State private var hovering = false

    var body: some View {
        let figures = StatsStripFigures.make(week: viewModel.week, typingWPM: viewModel.typingWPM)
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                figure(Self.leading(figures.words), suffix: " this week")
                figure(Self.leading(figures.pace, fallbackUnit: "wpm"))
                figure(Self.trailing(figures.saved))
                Spacer(minLength: VeloraSpacing.m)
                HStack(spacing: 3) {
                    Text("Stats")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .font(.system(size: 12.5))
                .foregroundStyle(VeloraBrand.accent)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? VeloraPanel.selection.opacity(0.4) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
            .veloraCard()
            .contentShape(RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .opacity(viewModel.weekLoaded ? 1 : 0.6)
        .accessibilityLabel("Stats")
        .accessibilityValue("This week: \(figures.words), \(figures.pace), \(figures.saved)")
        .accessibilityHint("Opens the stats sheet")
    }

    /// "1,240 words" → ("1,240", "words"); a bare "—" takes `fallbackUnit`.
    private static func leading(_ text: String, fallbackUnit: String = "") -> (String, String) {
        guard let space = text.firstIndex(of: " ") else { return (text, fallbackUnit) }
        return (String(text[..<space]), String(text[text.index(after: space)...]))
    }

    /// "2 h 10 m saved" → ("2 h 10 m", "saved").
    private static func trailing(_ text: String) -> (String, String) {
        guard let space = text.lastIndex(of: " ") else { return (text, "") }
        return (String(text[..<space]), String(text[text.index(after: space)...]))
    }

    /// A 20 pt serif numeral and its 12.5 pt label.
    private func figure(_ parts: (String, String), suffix: String = "") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(parts.0)
                .font(VeloraFont.serif(20))
                .monospacedDigit()
            Text(parts.1 + suffix)
                .font(.system(size: 12.5))
                .foregroundStyle(VeloraPanel.ink2)
        }
        .lineLimit(1)
    }
}

// MARK: - Sheet

/// The Stats sheet: range picker, a pace sentence, three tiles with deltas
/// and sparklines, and the words chart.
///
///     Stats                          [Today|7 Days|30 Days|All Time]  Done
///     You speak at 125 wpm, 3.1× your typing speed.
///     [Words ↑9%] [Time saved] [Dictations ↑4%]
///     ┌ Words per day ──────────── Best day Sep 30 · 1,240 words ┐
///     └──────────────────────────────────────────────────────────┘
struct StatsSheet: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var viewModel: StatsViewModel
    @Environment(\.dismiss) private var dismiss

    static let size = CGSize(width: 720, height: 560)
    private static let sectionSpacing: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            header
            Group {
                if viewModel.loaded && viewModel.insights.allTime.count == 0 {
                    emptyState
                } else {
                    dashboard
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(VeloraSpacing.xl)
        .frame(width: Self.size.width, height: Self.size.height)
        .onAppear { viewModel.reloadFull() }
    }

    private var header: some View {
        HStack(spacing: VeloraSpacing.m) {
            CardHeaderLabel(L10n.text("Stats"))
            Spacer(minLength: VeloraSpacing.m)
            VeloraSegmented(
                "Range", selection: $viewModel.range,
                options: StatsRange.allCases.map { ($0, $0.title) })
            Button("Done") { dismiss() }
                .buttonStyle(.capsule)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Dashboard

    private var dashboard: some View {
        let bars = StatsSeries.bars(range: viewModel.range, insights: viewModel.insights, detail: viewModel.detail)
        return ScrollView {
            VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                SerifHeadline(headline)
                tiles(bars: bars)
                wordsCard(bars: bars)
            }
            .padding(.bottom, VeloraSpacing.s)
        }
    }

    /// The pace sentence when there's enough speech to quote one, else
    /// "14,860 words in the last 30 days".
    private var headline: String {
        let stats = viewModel.stats
        return StatsHeadline.pace(words: stats.words, spokenMs: stats.spokenMs, typingWPM: viewModel.typingWPM)
            ?? StatsHeadline.words(stats.words, range: viewModel.range)
    }

    // MARK: Tiles

    /// Words · Time saved (the accent number) · Dictations, each with a delta
    /// or context line and a sparkline of the chart's buckets.
    private func tiles(bars: [StatsBar]) -> some View {
        let range = viewModel.range
        let insights = viewModel.insights
        let stats = viewModel.stats
        let previous = range.previousStats(in: insights)
        let saved = bars.map {
            Double(HistoryStore.minutesSaved(words: $0.words, spokenMs: $0.spokenMs, typingWPM: viewModel.typingWPM))
        }
        return StatsTileRow(spacing: VeloraSpacing.m) {
            StatTile(
                label: "Words", value: HistoryJournal.grouped(stats.words),
                trend: bars.map { Double($0.words) }
            ) {
                tileCaption(StatsFormat.delta(stats.words, previous?.words ?? 0, range: range) ?? noDelta)
            }
            StatTile(
                label: "Time saved", value: StatsFormat.clock(minutes: stats.minutesSaved(typingWPM: viewModel.typingWPM)),
                emphasis: .accent, trend: saved
            ) {
                tileCaption("at \(viewModel.typingWPM) wpm typing")
            }
            StatTile(
                label: "Dictations", value: HistoryJournal.grouped(stats.count),
                trend: bars.map { Double($0.count) }
            ) {
                tileCaption(StatsFormat.delta(stats.count, previous?.count ?? 0, range: range) ?? noDelta)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The caption when there's no delta: where all time starts, or that
    /// the earlier window was empty.
    private var noDelta: String {
        guard viewModel.range == .allTime else {
            return "Nothing to compare yet"
        }
        guard let firstDay = viewModel.insights.firstDay,
              let first = DayKeys.date(dayKey: firstDay, calendar: .current)
        else {
            return "All time"
        }
        return "Since " + first.formatted(.dateTime.day().month(.abbreviated).year())
    }

    private func tileCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
    }

    // MARK: Words chart

    private func wordsCard(bars: [StatsBar]) -> some View {
        StatsChartCard(
            title: StatsSeries.title(range: viewModel.range, insights: viewModel.insights),
            caption: StatsSeries.bestCaption(bars: bars, range: viewModel.range)
        ) {
            StatsWordsChart(bars: bars, range: viewModel.range)
        }
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            Spacer()
            SerifHeadline("No stats yet")
            Text("Dictate a few times and your totals appear here. Everything stays on this Mac.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380, alignment: .leading)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}


// MARK: - Shared day math

/// `yyyy-MM-dd` / `yyyy-MM` keys matching SQLite's, and label styles, in a
/// given calendar's time zone (the selftest pins Europe/London).
private enum DayKeys {
    /// Gregorian in `calendar`'s zone: the store's keys are Gregorian
    /// ASCII whatever calendar the user reads dates in.
    static func gregorian(_ calendar: Calendar) -> Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    /// "2026-09-08".
    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = gregorian(calendar).dateComponents([.year, .month, .day], from: date)
        return [pad(parts.year, 4), pad(parts.month, 2), pad(parts.day, 2)].joined(separator: "-")
    }

    /// "2026-09".
    static func monthKey(_ date: Date, calendar: Calendar) -> String {
        let parts = gregorian(calendar).dateComponents([.year, .month], from: date)
        return [pad(parts.year, 4), pad(parts.month, 2)].joined(separator: "-")
    }

    /// Local midnight of a "2026-09-08" key.
    static func date(dayKey: String, calendar: Calendar) -> Date? {
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else {
            return nil
        }
        return gregorian(calendar).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Local midnight on the 1st of a "2026-09" key.
    static func date(monthKey: String, calendar: Calendar) -> Date? {
        let parts = monthKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2 else {
            return nil
        }
        return gregorian(calendar).date(from: DateComponents(year: parts[0], month: parts[1], day: 1))
    }

    /// `base` rendered in `calendar`'s zone.
    static func style(_ base: Date.FormatStyle, _ calendar: Calendar) -> Date.FormatStyle {
        var style = base
        style.timeZone = calendar.timeZone
        return style
    }

    /// Zero-padded ASCII digits (never locale digits).
    private static func pad(_ value: Int?, _ width: Int) -> String {
        let digits = String(value ?? 0)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
