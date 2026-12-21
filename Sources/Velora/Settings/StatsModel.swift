import AppKit
import SwiftUI

// The Stats pane's data: the range, the pure maths behind every card (all
// selftested) and the view model. StatsPane.swift and StatsCharts.swift draw it.

// MARK: - Range

/// The Stats pane's time windows. The day maths mirrors the store's SQL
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

    var sharePeriod: IntelligenceShareCard.Period {
        switch self {
        case .today: return .today
        case .sevenDays: return .week
        case .thirtyDays: return .month
        case .allTime: return .allTime
        }
    }

    /// The exported card's file name: "velora-stats-7-days.png".
    var exportFileName: String {
        "velora-stats-" + title.lowercased().replacingOccurrences(of: " ", with: "-") + ".png"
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
        guard let wpm = speakingWPM(words: words, spokenMs: spokenMs) else {
            return nil
        }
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

    /// Words per speaking minute; nil under `minimumSpokenMs` of speech.
    static func speakingWPM(words: Int, spokenMs: Int) -> Double? {
        guard spokenMs >= minimumSpokenMs, words > 0 else {
            return nil
        }
        return Double(words) / (Double(spokenMs) / 60_000)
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

    /// "Since 11 Jun 2026" from the store's first-day key; nil without one.
    static func since(firstDay: String?, calendar: Calendar = .current) -> String? {
        guard let firstDay, let first = DayKeys.date(dayKey: firstDay, calendar: calendar) else {
            return nil
        }
        return "Since " + first.formatted(DayKeys.style(.dateTime.day().month(.abbreviated).year(), calendar))
    }
}

/// One app's share of the range's words.
struct StatsAppShare: Equatable {
    let name: String
    let words: Int
    /// Share of ALL words in the range (not of the shown apps), so the
    /// shown percentages never exceed 100 together.
    let percent: Int
}

/// Whole percentages that total exactly 100 (largest remainder): floor
/// every share, then hand the leftover points to the biggest remainders,
/// earlier entries first on a tie. Integer maths, so no float drift.
///
///     335 / 335 / 330  →  33.5 / 33.5 / 33.0  →  34 / 33 / 33
///     (plain rounding: 34 / 34 / 33 = 101)
enum StatsPercent {
    static func allocate(_ parts: [Int]) -> [Int] {
        let total = parts.reduce(0, +)
        guard total > 0 else {
            return parts.map { _ in 0 }
        }

        var result = parts.map { $0 * 100 / total }
        let remainders = parts.map { $0 * 100 % total }
        let leftover = 100 - result.reduce(0, +)
        let order = parts.indices.sorted { (remainders[$0], $1) > (remainders[$1], $0) }
        for index in order.prefix(leftover) {
            result[index] += 1
        }
        return result
    }
}

enum StatsTopApps {
    static let shown = 4

    /// Top `shown` apps by words with their share of the whole range.
    /// Shares are allocated across every app, then cut, so the shown ones
    /// never add up past 100.
    static func shares(_ slices: [HistoryStore.BreakdownSlice]) -> [StatsAppShare] {
        let total = slices.reduce(0) { $0 + $1.words }
        guard total > 0 else { return [] }
        let ranked = slices.sorted { $0.words > $1.words }
        let percents = StatsPercent.allocate(ranked.map(\.words))
        return zip(ranked, percents).prefix(shown).map { slice, percent in
            StatsAppShare(name: slice.name, words: slice.words, percent: percent)
        }
    }
}


/// The selected range's hour buckets, apps, modes and latency, from the
/// store's uncapped SQL summary (`HistoryStore.rangeSummary`), so every card
/// describes the same rows as the headline.
struct StatsRangeDetail: Equatable {
    static let hoursPerDay = 24
    /// Nearest-rank percentile for "slowest 5 %".
    static let slowestPercentile = 0.95

    var hourlyWords: [Int] = Array(repeating: 0, count: hoursPerDay)
    /// Dictations and speaking time per hour: today's tile sparklines.
    var hourlyCounts: [Int] = Array(repeating: 0, count: hoursPerDay)
    var hourlySpokenMs: [Int] = Array(repeating: 0, count: hoursPerDay)
    var apps: [HistoryStore.BreakdownSlice] = []
    /// The newest bundle id seen for each app name: the Top apps icons.
    var appBundles: [String: String] = [:]
    /// Words per mode (display name): the Modes bar.
    var modes: [HistoryStore.BreakdownSlice] = []
    /// Every stop-to-final wall time (`finalizationMs`), ascending: the
    /// Speed histogram.
    var readyMs: [Int] = []
    /// Stop-to-final wall time (`finalizationMs`) percentiles.
    var readyMedianMs: Int?
    var readySlowestMs: Int?
    /// Words per weekday × hour, from the store's grid query.
    var weekdayHour: [HistoryStore.WeekdayHourSample] = []

    /// Lays the store's summary into the cards' shapes: 24 hour buckets,
    /// modes folded to display names ("" and "default" both read
    /// "Default"), and the latency percentiles.
    static func make(
        summary: HistoryStore.RangeSummary, weekdayHour: [HistoryStore.WeekdayHourSample] = []
    ) -> StatsRangeDetail {
        var detail = StatsRangeDetail()
        for sample in summary.hours where (0..<hoursPerDay).contains(sample.hour) {
            detail.hourlyWords[sample.hour] += sample.words
            detail.hourlyCounts[sample.hour] += sample.count
            detail.hourlySpokenMs[sample.hour] += sample.spokenMs
        }

        detail.apps = summary.apps
        detail.appBundles = summary.appBundles
        var modeWords: [String: (count: Int, words: Int)] = [:]
        for slice in summary.modes {
            let name = HistoryJournal.modeName(slice.name)
            let entry = modeWords[name] ?? (0, 0)
            modeWords[name] = (entry.count + slice.count, entry.words + slice.words)
        }
        detail.modes = slices(modeWords)

        detail.readyMs = summary.readyMs
        detail.readyMedianMs = percentile(detail.readyMs, 0.5)
        detail.readySlowestMs = percentile(detail.readyMs, slowestPercentile)
        detail.weekdayHour = weekdayHour
        return detail
    }

    /// Tallies as slices, most words first (ties by name, so the order is
    /// stable across reloads).
    private static func slices(_ tally: [String: (count: Int, words: Int)]) -> [HistoryStore.BreakdownSlice] {
        tally
            .map { HistoryStore.BreakdownSlice(name: $0.key, count: $0.value.count, words: $0.value.words) }
            .sorted { ($0.words, $1.name) > ($1.words, $0.name) }
    }

    /// Nearest-rank percentile of an ascending list; nil when empty.
    static func percentile(_ sorted: [Int], _ p: Double) -> Int? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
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

/// The Speed histogram: stop-to-final times in 1 s bins, everything
/// from 10 s up in one overflow bin.
///
///     0 s  1 s  2 s … 9 s  10 s+
///     ▇▇   ▅▅   ▂▂    ·    ▁▁
enum StatsLatency {
    static let binSeconds = 1
    static let overflowSeconds = 10
    static let binCount = overflowSeconds / binSeconds + 1
    /// Fewer samples than this draw a note instead of a histogram.
    static let minimumSamples = 5

    struct Bin: Equatable, Identifiable {
        /// Lower edge in seconds.
        let start: Int
        let count: Int

        var isOverflow: Bool { start >= StatsLatency.overflowSeconds }
        var id: Int { start }
    }

    struct AdaptiveBin: Equatable, Identifiable {
        let startMs: Int
        let widthMs: Int
        let count: Int
        let isOverflow: Bool

        var id: Int { startMs }
        var startSeconds: Double { Double(startMs) / 1000.0 }
        var endSeconds: Double { Double(startMs + widthMs) / 1000.0 }
    }

    struct AdaptiveDistribution: Equatable {
        let bins: [AdaptiveBin]
        let stepMs: Int
        let overflowMs: Int

        var maxSeconds: Double { Double(overflowMs + stepMs) / 1000.0 }
        var overflowSeconds: Double { Double(overflowMs) / 1000.0 }
    }

    static func bins(_ ms: [Int]) -> [Bin] {
        var counts = Array(repeating: 0, count: binCount)
        for value in ms {
            let index = min(max(value, 0) / (binSeconds * 1000), binCount - 1)
            counts[index] += 1
        }
        return counts.enumerated().map { Bin(start: $0.offset * binSeconds, count: $0.element) }
    }

    /// Fits the bucket width and X-axis range to the actual p95 so fast
    /// on-device dictations fill the chart instead of huddling in the first
    /// 20% of a 10-second axis.
    static func adaptive(_ ms: [Int], p95Ms: Int) -> AdaptiveDistribution {
        let stepMs: Int
        let regularBins: Int
        if p95Ms <= 1_800 {
            stepMs = 250
            regularBins = 8   // 0..2.0 s + 2.0 s+
        } else if p95Ms <= 3_800 {
            stepMs = 500
            regularBins = 8   // 0..4.0 s + 4.0 s+
        } else {
            stepMs = 1_000
            regularBins = 10  // 0..10 s + 10 s+
        }
        let overflowMs = regularBins * stepMs
        var counts = Array(repeating: 0, count: regularBins + 1)
        for value in ms {
            let index = min(max(value, 0) / stepMs, regularBins)
            counts[index] += 1
        }
        let bins = counts.enumerated().map { idx, count in
            AdaptiveBin(
                startMs: idx * stepMs,
                widthMs: stepMs,
                count: count,
                isOverflow: idx == regularBins)
        }
        return AdaptiveDistribution(bins: bins, stepMs: stepMs, overflowMs: overflowMs)
    }
}

/// The Modes bar: the top modes by words, the rest folded into "Other".
enum StatsModes {
    static let shown = 3
    static let otherName = "Other"

    /// Shares of ALL words in the range, top `shown` first, then Other.
    static func shares(_ slices: [HistoryStore.BreakdownSlice]) -> [StatsAppShare] {
        let total = slices.reduce(0) { $0 + $1.words }
        guard total > 0 else {
            return []
        }

        let ranked = slices.sorted { $0.words > $1.words }
        var groups = ranked.prefix(shown).map { (name: $0.name, words: $0.words) }
        let rest = ranked.dropFirst(shown).reduce(0) { $0 + $1.words }
        if rest > 0 {
            groups.append((name: otherName, words: rest))
        }
        // The bar shows exactly these groups, so they total 100.
        let percents = StatsPercent.allocate(groups.map(\.words))
        return zip(groups, percents).map { group, percent in
            StatsAppShare(name: group.name, words: group.words, percent: percent)
        }
    }
}

/// One day of the "Last 12 weeks" calendar.
struct StatsCalendarCell: Equatable, Identifiable {
    let date: Date
    /// Week column, 0 = the oldest week.
    let column: Int
    /// Weekday row, 0 = the locale's first weekday.
    let row: Int
    let words: Int

    var id: Date { date }
}

/// Lays the last `HistoryStore.heatmapDays` days out in weekday rows and
/// week columns, today in the last cell.
///
///          col 0   col 1  …  col 12
///     Mon          ■          ■
///     Tue          ■          ■  ← today
///     Wed   ■      ■
enum StatsCalendar {
    static func cells(
        daily: [HistoryStore.DaySample], now: Date = Date(), calendar: Calendar = .current
    ) -> [StatsCalendarCell] {
        let words = Dictionary(daily.map { ($0.day, $0.words) }, uniquingKeysWith: +)
        let today = calendar.startOfDay(for: now)
        let dayCount = HistoryStore.heatmapDays
        guard let first = calendar.date(byAdding: .day, value: -(dayCount - 1), to: today) else {
            return []
        }

        let firstRow = StatsWeekdays.row(of: first, calendar: calendar)
        return (0..<dayCount).compactMap { index in
            guard let date = calendar.date(byAdding: .day, value: index, to: first) else {
                return nil
            }
            let slot = index + firstRow
            return StatsCalendarCell(
                date: date, column: slot / StatsWeekdays.count, row: slot % StatsWeekdays.count,
                words: words[DayKeys.dayKey(date, calendar: calendar)] ?? 0)
        }
    }

    /// A month name over the first week column that starts in it. A label
    /// one column before the next is dropped, so two never collide.
    ///
    ///     Sep         Oct             Nov
    ///     ■ ■ ■ ■ ■ ■ ■ ■ ■ ■ ■ ■ ■
    static func monthLabels(
        _ cells: [StatsCalendarCell], calendar: Calendar = .current
    ) -> [MonthLabel] {
        var firstOfColumn: [Int: Date] = [:]
        for cell in cells where firstOfColumn[cell.column] == nil {
            firstOfColumn[cell.column] = cell.date
        }
        let style = DayKeys.style(.dateTime.month(.abbreviated), calendar)
        var labels: [MonthLabel] = []
        var lastMonth: Int?
        for column in firstOfColumn.keys.sorted() {
            guard let date = firstOfColumn[column] else { continue }
            let month = calendar.component(.month, from: date)
            guard month != lastMonth else { continue }
            lastMonth = month
            if let previous = labels.last, column - previous.column < minimumLabelGap {
                labels.removeLast()
            }
            labels.append(MonthLabel(column: column, text: date.formatted(style)))
        }
        return labels
    }

    /// The days of the live streak: the run of active days ending today, or
    /// yesterday when today has no dictation yet.
    static func streakDates(_ cells: [StatsCalendarCell], currentStreak: Int) -> Set<Date> {
        guard currentStreak > 0,
              let lastActive = cells.lastIndex(where: { $0.words > 0 }),
              lastActive >= cells.count - 2
        else {
            return []
        }

        var dates: Set<Date> = []
        var index = lastActive
        while index >= 0, cells[index].words > 0, dates.count < currentStreak {
            dates.insert(cells[index].date)
            index -= 1
        }
        return dates
    }

    /// A day's shade, 0 (idle) to `levels` (the busiest quarter of the peak).
    static func level(words: Int, peak: Int) -> Int {
        guard words > 0, peak > 0 else {
            return 0
        }
        return min(levels, (words * levels + peak - 1) / peak)
    }

    struct MonthLabel: Equatable {
        let column: Int
        let text: String
    }

    static let levels = 4
    /// Columns a month label needs before the next one may follow.
    private static let minimumLabelGap = 2
}

/// Weekday rows in the locale's order (Monday first in most of Europe,
/// Sunday first in the US).
enum StatsWeekdays {
    static let count = 7

    /// Weekday numbers (1 = Sunday) in display order.
    static func order(calendar: Calendar) -> [Int] {
        (0..<count).map { (calendar.firstWeekday - 1 + $0) % count + 1 }
    }

    /// 0-based display row of `date`'s weekday.
    static func row(of date: Date, calendar: Calendar) -> Int {
        (calendar.component(.weekday, from: date) - calendar.firstWeekday + count) % count
    }

    /// "Mon".
    static func symbol(_ weekday: Int, calendar: Calendar) -> String {
        calendar.shortWeekdaySymbols[(weekday - 1) % count]
    }
}

/// The Active days tile: days with a dictation against the days in range.
enum StatsActivity {
    struct Days: Equatable {
        let active: Int
        let total: Int
    }

    /// All time runs from the first active day through today, inclusive.
    static func activeDays(
        range: StatsRange, insights: HistoryStore.Insights,
        now: Date = Date(), calendar: Calendar = .current
    ) -> Days {
        let today = calendar.startOfDay(for: now)
        switch range {
        case .today:
            return Days(active: insights.today.count > 0 ? 1 : 0, total: 1)
        case .sevenDays, .thirtyDays:
            let total = range.dayCount ?? 0
            let start = calendar.date(byAdding: .day, value: -(total - 1), to: today) ?? today
            // yyyy-MM-dd keys sort in date order.
            let startKey = DayKeys.dayKey(start, calendar: calendar)
            return Days(active: insights.daily.filter { $0.day >= startKey }.count, total: total)
        case .allTime:
            guard let firstDay = insights.firstDay,
                  let first = DayKeys.date(dayKey: firstDay, calendar: calendar)
            else {
                return Days(active: 0, total: 0)
            }
            let span = calendar.dateComponents([.day], from: first, to: today).day ?? 0
            return Days(active: insights.activeDayCount, total: max(span, 0) + 1)
        }
    }

    /// Days the tile's dot strip draws. Today (the Streak tile) shows its
    /// week; all time shows the last 30 days, since `insights.daily` only
    /// reaches back `HistoryStore.heatmapDays` and 84 dots don't fit a tile.
    static let weekStrip = 7
    static let monthStrip = 30

    /// One flag per day, oldest first, today last: true when that day has
    /// a dictation.
    ///
    ///     7 days:  ● ● ● ● ○ ○ ○    (Sep 2 … Sep 8)
    static func strip(
        range: StatsRange, insights: HistoryStore.Insights,
        now: Date = Date(), calendar: Calendar = .current
    ) -> [Bool] {
        let count: Int
        switch range {
        case .today, .sevenDays: count = weekStrip
        case .thirtyDays, .allTime: count = monthStrip
        }

        let active = Set(insights.daily.filter { $0.count > 0 }.map(\.day))
        let today = calendar.startOfDay(for: now)
        return (0..<count).reversed().map { back in
            guard let date = calendar.date(byAdding: .day, value: -back, to: today) else {
                return false
            }
            return active.contains(DayKeys.dayKey(date, calendar: calendar))
        }
    }
}

/// What the Dictionary has learned, for the Accuracy & learning card: the
/// words the user added, the corrections taken from their edits, and the
/// words found in their dictations.
struct StatsLearning: Equatable {
    var added = 0
    var learned = 0
    var automatic = 0

    var total: Int { added + learned + automatic }

    static func make(rows: [DictionaryRow]) -> StatsLearning {
        var result = StatsLearning()
        for row in rows {
            switch row.source {
            case .added: result.added += 1
            case .learned: result.learned += 1
            case .automatic: result.automatic += 1
            }
        }
        return result
    }

    /// "Cleanup rewrote 120 of 400 dictations", "You edited 3 of 41
    /// afterwards". Each drops out when its rows carry no data.
    static func qualityNotes(_ stats: HistoryStore.WindowStats) -> [String] {
        var notes: [String] = []
        if stats.cleanupKnown > 0 {
            notes.append("Cleanup rewrote \(HistoryJournal.grouped(stats.cleanupChanged)) of "
                         + HistoryJournal.plural(stats.cleanupKnown, "dictation"))
        }
        if stats.qualityObserved > 0 {
            notes.append("You edited \(HistoryJournal.grouped(stats.qualityEdited)) of "
                         + "\(HistoryJournal.grouped(stats.qualityObserved)) afterwards")
        }
        return notes
    }
}

// MARK: - View model

/// Backs History's stats strip and the Stats pane. The strip needs one small
/// query (the last 7 days); the pane's aggregates are full-table SQL scans,
/// so they load off the main thread, as does the per-range detail (hours,
/// apps, modes, ready times and the weekday × hour grid).
final class StatsViewModel: ObservableObject {
    @Published private(set) var week = HistoryStore.WindowStats()
    @Published private(set) var weekLoaded = false
    @Published private(set) var insights = HistoryStore.Insights()
    @Published var range: StatsRange = StatsViewModel.lastRange {
        didSet {
            guard range != oldValue else { return }
            Self.lastRange = range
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
    private var detailGeneration = 0

    /// The range the pane last showed, so leaving Stats and coming back
    /// keeps it for as long as Velora runs.
    private static var lastRange = StatsRange.sevenDays

    init(history: HistoryStore) {
        self.history = history
    }

    var stats: HistoryStore.WindowStats { range.stats(in: insights) }

    /// The share card for the current range: numbers only.
    var shareCard: IntelligenceShareCard {
        IntelligenceShareCard(
            period: range.sharePeriod,
            words: stats.words,
            dictations: stats.count,
            minutesSaved: stats.minutesSaved(typingWPM: typingWPM),
            currentStreakDays: insights.currentStreak,
            speakingWPM: StatsHeadline.speakingWPM(words: stats.words, spokenMs: stats.spokenMs)
                .map { Int($0.rounded()) })
    }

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

    /// The pane's aggregates and the current range's detail.
    func reloadFull() {
        if Self.loadsInline {
            insights = history.insights()
            detail = Self.loadDetail(store: history, range: range)
            typingWPM = AppConfig.shared.typingWPM
            loaded = true
            return
        }

        generation += 1
        detailGeneration += 1
        let generation = generation
        let detailGeneration = detailGeneration
        let store = history
        let range = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fresh = store.insights()
            let detail = Self.loadDetail(store: store, range: range)
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.insights = fresh
                self.typingWPM = AppConfig.shared.typingWPM
                self.loaded = true
                // A range picked while this ran has its own detail load on
                // the way; only the stale detail is dropped, never the pane.
                if self.detailGeneration == detailGeneration {
                    self.detail = detail
                }
            }
        }
    }

    private func reloadDetail() {
        if Self.loadsInline {
            detail = Self.loadDetail(store: history, range: range)
            return
        }

        detailGeneration += 1
        let detailGeneration = detailGeneration
        let store = history
        let range = range
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detail = Self.loadDetail(store: store, range: range)
            DispatchQueue.main.async {
                guard let self, self.detailGeneration == detailGeneration else { return }
                self.detail = detail
            }
        }
    }

    /// Reads the typing speed again after the Time saved popover changed it.
    func refreshTypingWPM() {
        typingWPM = AppConfig.shared.typingWPM
    }

    /// The range's SQL summary plus the weekday × hour grid for the heatmap.
    private static func loadDetail(store: HistoryStore, range: StatsRange) -> StatsRangeDetail {
        StatsRangeDetail.make(
            summary: store.rangeSummary(daysBack: range.daysBack),
            weekdayHour: store.weekdayHourWords(daysBack: range.daysBack))
    }
}

// MARK: - Strip

/// The History strip's figures: words, speaking pace and time saved over the
/// last 7 days. Pure, so the selftest pins the wording.
enum StatsStripFigures {
    struct Figures: Equatable {
        let words: String
        /// "118 wpm", or "—" under a minute of speech.
        let pace: String
        let saved: String
    }

    static func make(week: HistoryStore.WindowStats, typingWPM: Int) -> Figures {
        let pace = StatsHeadline.speakingWPM(words: week.words, spokenMs: week.spokenMs)
            .map { "\(Int($0.rounded())) wpm" } ?? "—"
        return Figures(
            words: HistoryJournal.plural(week.words, "word"),
            pace: pace,
            saved: StatsFormat.clock(minutes: week.minutesSaved(typingWPM: typingWPM)) + " saved")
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
