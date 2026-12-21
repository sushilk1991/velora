import AppKit
import SwiftUI

// The Stats pane and History's one-line strip that opens it. The numbers
// come from StatsModel.swift, the charts from StatsCharts.swift, the
// shareable card from StatsShareCard.swift.

// MARK: - History strip

/// One line above the History journal: this week at a glance. Clicking it
/// opens the Stats pane.
///
///     1,240 words this week · 118 wpm · 41 m saved                  Stats ›
struct StatsStrip: View {
    @ObservedObject var viewModel: StatsViewModel
    let open: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                        // The chevron leans toward Stats under the pointer.
                        .offset(x: hovering && !reduceMotion ? 2 : 0)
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
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
        .animation(VeloraMotion.quick, value: hovering)
        .opacity(viewModel.weekLoaded ? 1 : 0.6)
        .accessibilityLabel("Stats")
        .accessibilityValue("This week: \(figures.words), \(figures.pace), \(figures.saved)")
        .accessibilityHint("Opens Stats")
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
                .contentTransition(.numericText())
                .animation(VeloraMotion.unlessReduced(VeloraMotion.springSlow, reduceMotion), value: parts.0)
            Text(parts.1 + suffix)
                .font(.system(size: 12.5))
                .foregroundStyle(VeloraPanel.ink2)
        }
        .lineLimit(1)
    }
}

// MARK: - Header controls

/// The Stats pane's title-row controls: the range picker and the Share
/// button, which opens the system share sheet with the card for that range.
struct StatsHeaderControls: View {
    @ObservedObject var viewModel: StatsViewModel
    let theme: StatsShareTheme

    var body: some View {
        HStack(spacing: VeloraSpacing.s) {
            VeloraSegmented(
                "Range", selection: $viewModel.range,
                options: StatsRange.allCases.map { ($0, $0.title) })
            StatsShareLink(card: viewModel.shareCard, theme: theme) {
                Label("Share", systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.primaryCapsule)
            .disabled(viewModel.loaded && viewModel.insights.allTime.count == 0)
        }
        // The title gives way first: at the window's minimum width the
        // Share label must not shrink to an ellipsis.
        .fixedSize()
    }
}

/// The system share sheet for a stats card. The card renders only when the
/// sheet asks for it; a symbol stands in for it in the sheet's header.
struct StatsShareLink<Label: View>: View {
    let card: IntelligenceShareCard
    let theme: StatsShareTheme
    @ViewBuilder var label: Label

    var body: some View {
        ShareLink(
            item: StatsShareImage(card: card, theme: theme),
            preview: SharePreview(
                IntelligenceShareCard.title, image: Image(systemName: MainPane.stats.symbol))
        ) {
            label
        }
        .help("Numbers only. Never your words, app names or contacts.")
    }
}

// MARK: - Pane

/// The Stats pane: the title row with the range and Share, a serif pace
/// sentence, four tiles, the words chart, then the breakdown cards and the
/// share card.
///
///     Stats                       [Today|7 Days|30 Days|All Time] [Share]
///     You speak at 125 wpm, 3.1× your typing speed.
///     [Words ↑9%] [Time saved] [Dictations ↑4%] [Active days 21 of 30]
///     ┌ Words per day ──────────── Best day Sep 30 · 1,240 words ┐
///     ┌ When you speak ────────────────┐ ┌ Top apps ─────┐
///     ┌ Speed ─────────────────────────┐ ┌ Modes ────────┐
///     ┌ Last 12 weeks ───────┐ ┌ Accuracy & learning ────┐
///     ┌ Share your stats ────────────────────────────────┐
struct StatsPane: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var selection: MainWindowSelection
    @StateObject private var vm: StatsViewModel
    @State private var editingTypingSpeed = false
    @State private var copied = false
    @State private var copyGeneration = 0
    @State private var exportError: String?
    @Environment(\.colorScheme) private var colorScheme

    private static let sectionSpacing: CGFloat = VeloraSpacing.m
    /// Widths of the narrow card beside a flexible one.
    private static let appsWidth: CGFloat = 300
    private static let modesWidth: CGFloat = 300
    /// The typing-speed popover's stepper bounds (words per minute).
    private static let typingRange = 10...200
    private static let typingStep = 5
    private static let popoverWidth: CGFloat = 260
    /// The card preview's share of the exported card's size.
    private static let previewScale: CGFloat = 0.62
    private static let copiedFlash: TimeInterval = 1.6
    private static let emptyRange = "Nothing in this range yet"

    init(model: SettingsModel, selection: MainWindowSelection, history: HistoryStore) {
        self.model = model
        self.selection = selection
        _vm = StateObject(wrappedValue: StatsViewModel(history: history))
    }

    /// Snapshot entry point: a view model already set to a range.
    init(model: SettingsModel, selection: MainWindowSelection, viewModel: StatsViewModel) {
        self.model = model
        self.selection = selection
        _vm = StateObject(wrappedValue: viewModel)
    }

    private var theme: StatsShareTheme { StatsShareTheme(colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            PaneHeader(title: MainPane.stats.title) {
                StatsHeaderControls(viewModel: vm, theme: theme)
            }
            Group {
                if vm.loaded && vm.insights.allTime.count == 0 {
                    emptyState
                } else {
                    dashboard
                        // Nothing until the first load lands, so the pane
                        // never flashes a page of zeros.
                        .opacity(vm.loaded ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { vm.reloadFull() }
        .onReceive(NotificationCenter.default.publisher(for: .veloraHistoryChanged)) { _ in
            vm.reloadFull()
        }
        .onChange(of: model.typingWPM) { vm.refreshTypingWPM() }
        .onChange(of: vm.range) { exportError = nil }
    }

    // MARK: Dashboard

    private var dashboard: some View {
        let bars = StatsSeries.bars(range: vm.range, insights: vm.insights, detail: vm.detail)
        return ScrollView {
            VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                SerifHeadline(headline)
                    .padding(.top, VeloraSpacing.xs)
                    .padding(.bottom, VeloraSpacing.xs)
                tiles(bars: bars)
                wordsCard(bars: bars)
                // Cards in a row stretch to the tallest one.
                HStack(alignment: .top, spacing: VeloraSpacing.m) {
                    if vm.range != .today {
                        whenCard
                        appsCard.frame(width: Self.appsWidth)
                    } else {
                        appsCard
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: VeloraSpacing.m) {
                    speedCard
                    modesCard.frame(width: Self.modesWidth)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: VeloraSpacing.m) {
                    calendarCard
                    learningCard
                }
                .fixedSize(horizontal: false, vertical: true)
                shareCard
            }
            // Room for the cards' paper shadow inside the scroll view's clip.
            .padding(.horizontal, 2)
            .padding(.bottom, VeloraSpacing.xl)
        }
        .padding(.horizontal, -2)
    }

    /// The pace sentence when there's enough speech to quote one, else
    /// "14,860 words in the last 30 days".
    private var headline: String {
        let stats = vm.stats
        return StatsHeadline.pace(words: stats.words, spokenMs: stats.spokenMs, typingWPM: vm.typingWPM)
            ?? StatsHeadline.words(stats.words, range: vm.range)
    }

    // MARK: Tiles

    /// Words · Time saved (the accent number) · Dictations · Active days,
    /// each with a delta or context line and a sparkline of the chart's
    /// buckets (Active days: a dot per day). Today swaps Active days for
    /// the streak.
    ///
    /// Four across while every caption fits on one line in an equal quarter
    /// (`StatsTileRow`); narrower, a 2 × 2 grid, so "at 40 wpm typing ·
    /// Change…" is never clipped.
    ///
    ///     ┌ Words ┐┌ Saved ┐┌ Dict. ┐┌ Days ┐      ┌ Words ─┐┌ Saved ─┐
    ///     └───────┘└───────┘└───────┘└──────┘  or  ┌ Dict. ─┐┌ Days ──┐
    private func tiles(bars: [StatsBar]) -> some View {
        ViewThatFits(in: .horizontal) {
            StatsTileRow(spacing: VeloraSpacing.m) {
                wordsTile(bars: bars)
                savedTile(bars: bars)
                dictationsTile(bars: bars)
                activityTile
            }
            .fixedSize(horizontal: false, vertical: true)
            Grid(horizontalSpacing: VeloraSpacing.m, verticalSpacing: VeloraSpacing.m) {
                GridRow {
                    wordsTile(bars: bars)
                    savedTile(bars: bars)
                }
                GridRow {
                    dictationsTile(bars: bars)
                    activityTile
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func wordsTile(bars: [StatsBar]) -> some View {
        let previous = vm.range.previousStats(in: vm.insights)
        return StatTile(
            label: "Words", value: HistoryJournal.grouped(vm.stats.words),
            trend: .series(bars.map { Double($0.words) })
        ) {
            tileCaption(StatsFormat.delta(vm.stats.words, previous?.words ?? 0, range: vm.range) ?? noDelta)
        }
    }

    private func savedTile(bars: [StatsBar]) -> some View {
        let saved = bars.map {
            Double(HistoryStore.minutesSaved(words: $0.words, spokenMs: $0.spokenMs, typingWPM: vm.typingWPM))
        }
        return StatTile(
            label: "Time saved", value: StatsFormat.clock(minutes: vm.stats.minutesSaved(typingWPM: vm.typingWPM)),
            emphasis: .accent, trend: .series(saved)
        ) {
            typingSpeedCaption
        }
    }

    private func dictationsTile(bars: [StatsBar]) -> some View {
        let previous = vm.range.previousStats(in: vm.insights)
        return StatTile(
            label: "Dictations", value: HistoryJournal.grouped(vm.stats.count),
            trend: .series(bars.map { Double($0.count) })
        ) {
            tileCaption(StatsFormat.delta(vm.stats.count, previous?.count ?? 0, range: vm.range) ?? noDelta)
        }
    }

    /// Today has no "of N days", so its fourth tile is the streak. Every
    /// other range shows active days with the current and longest streak;
    /// the live streak's dots draw in the warm accent.
    @ViewBuilder
    private var activityTile: some View {
        let current = vm.insights.currentStreak
        let longest = vm.insights.longestStreak
        let strip = StatTileTrend.days(
            StatsActivity.strip(range: vm.range, insights: vm.insights),
            streak: current)
        if vm.range == .today {
            StatTile(
                label: "Streak",
                value: HistoryJournal.plural(current, "day"),
                trend: strip
            ) {
                streakCaption(current: current, longest: longest, showCurrent: false)
            }
        } else {
            let days = StatsActivity.activeDays(range: vm.range, insights: vm.insights)
            StatTile(
                label: "Active days",
                value: "\(HistoryJournal.grouped(days.active)) of \(HistoryJournal.grouped(days.total))",
                trend: strip
            ) {
                streakCaption(current: current, longest: longest, showCurrent: true)
            }
        }
    }

    @ViewBuilder
    private func streakCaption(current: Int, longest: Int, showCurrent: Bool) -> some View {
        if showCurrent && current > 0 {
            HStack(spacing: 4) {
                Image(systemName: "flame.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(VeloraBrand.warm)
                tileCaption("\(HistoryJournal.plural(current, "day")) streak · best \(longest)")
            }
        } else {
            tileCaption("Best streak \(HistoryJournal.plural(longest, "day"))")
        }
    }

    /// The caption when there's no delta: where all time starts, or that
    /// the earlier window was empty.
    private var noDelta: String {
        guard vm.range == .allTime else {
            return "Nothing to compare yet"
        }
        return StatsFormat.since(firstDay: vm.insights.firstDay) ?? "All time"
    }

    private func tileCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(VeloraPanel.ink2)
            .monospacedDigit()
            .lineLimit(1)
    }

    /// "at 40 wpm typing · Change…": the popover edits the speed Time saved
    /// is measured against (Settings has no other control for it).
    private var typingSpeedCaption: some View {
        HStack(spacing: 3) {
            tileCaption("at \(vm.typingWPM) wpm typing ·")
            // The only typing-speed control: the text truncates first.
            Button("Change…") { editingTypingSpeed = true }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(VeloraBrand.link)
                .fixedSize()
                .layoutPriority(1)
                .veloraPopover(isPresented: $editingTypingSpeed, label: "Typing speed") {
                    typingSpeedEditor
                }
        }
    }

    private var typingSpeedEditor: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            Stepper(value: $model.typingWPM, in: Self.typingRange, step: Self.typingStep) {
                Text("Typing speed: \(model.typingWPM) wpm")
                    .monospacedDigit()
            }
            Text("Time saved compares your speaking time with typing the same words at this speed.")
                .font(.system(size: 11.5))
                .foregroundStyle(VeloraPanel.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(VeloraSpacing.l)
        .frame(width: Self.popoverWidth)
    }

    // MARK: Words chart

    private func wordsCard(bars: [StatsBar]) -> some View {
        StatsChartCard(
            title: StatsSeries.title(range: vm.range, insights: vm.insights),
            caption: StatsSeries.bestCaption(bars: bars, range: vm.range)
        ) {
            StatsWordsChart(bars: bars, range: vm.range)
        }
    }

    // MARK: When and where

    private var whenCard: some View {
        StatsChartCard(title: "When you speak", caption: "Words by hour, \(vm.range.windowPhrase)") {
            if vm.detail.weekdayHour.isEmpty {
                StatsEmptyNote(text: Self.emptyRange)
            } else {
                StatsHourHeatmap(cells: vm.detail.weekdayHour)
            }
        }
    }

    private var appsCard: some View {
        let shares = StatsTopApps.shares(vm.detail.apps)
        return StatsChartCard(title: "Top apps", caption: shares.isEmpty ? nil : "Share of words") {
            if shares.isEmpty {
                StatsEmptyNote(text: Self.emptyRange)
            } else {
                StatsTopAppsChart(shares: shares, bundles: vm.detail.appBundles)
            }
        }
    }

    // MARK: Speed and modes

    private var speedCard: some View {
        let ready = vm.detail.readyMs
        let enough = ready.count >= StatsLatency.minimumSamples
        let medianMs = vm.detail.readyMedianMs ?? 0
        let slowMs = vm.detail.readySlowestMs ?? 0
        return StatsChartCard(title: "Speed", caption: enough ? speedCaption : nil) {
            if enough {
                StatsLatencyChart(
                    distribution: StatsLatency.adaptive(ready, p95Ms: slowMs),
                    medianMs: medianMs,
                    slowMs: slowMs,
                    averageSpeechMs: vm.stats.averageSttMs,
                    averageCleanupMs: vm.stats.averageCleanupWallMs)
            } else {
                StatsEmptyNote(text: "Not enough dictations yet")
            }
        }
    }

    /// "Median 0.9 s · 95% under 2.1 s": stop to finished text.
    private var speedCaption: String {
        let median = HistoryJournal.latency(ms: vm.detail.readyMedianMs ?? 0)
        let slow = HistoryJournal.latency(ms: vm.detail.readySlowestMs ?? 0)
        return "Median \(median) · 95% under \(slow)"
    }

    private var modesCard: some View {
        let shares = StatsModes.shares(vm.detail.modes)
        return StatsChartCard(title: "Modes", caption: shares.isEmpty ? nil : "Share of words") {
            if shares.isEmpty {
                StatsEmptyNote(text: Self.emptyRange)
            } else {
                StatsModesChart(shares: shares)
            }
        }
    }

    // MARK: Calendar and learning

    /// The 12-week grid with its three numbers beside it, or under it when
    /// the card is too narrow for both.
    private var calendarCard: some View {
        let cells = StatsCalendar.cells(daily: vm.insights.heatmapDaily)
        let grid = StatsActivityCalendar(cells: cells, currentStreak: vm.insights.currentStreak)
        return StatsChartCard(title: "Last 12 weeks") {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: VeloraSpacing.xl) {
                    grid
                    VStack(alignment: .leading, spacing: VeloraSpacing.m) {
                        calendarFigures
                    }
                    .padding(.top, VeloraSpacing.m)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: VeloraSpacing.m) {
                    grid
                    HStack(alignment: .top, spacing: VeloraSpacing.xl) {
                        calendarFigures
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var calendarFigures: some View {
        let active = vm.insights.heatmapDaily.count
        StatsFigure(
            value: HistoryJournal.grouped(active),
            label: active == 1 ? "active day" : "active days")
        StatsFigure(
            value: HistoryJournal.plural(vm.insights.currentStreak, "day"),
            label: "current streak", symbol: "flame.fill", tint: VeloraBrand.warm)
        StatsFigure(
            value: HistoryJournal.plural(vm.insights.longestStreak, "day"),
            label: "longest streak")
    }

    /// What the Dictionary holds and what cleanup and your edits did in
    /// this range, with the way into the Dictionary.
    private var learningCard: some View {
        let learning = StatsLearning.make(rows: model.dictionaryRows)
        let notes = StatsLearning.qualityNotes(vm.stats)
        return GroupCard(
            header: "Accuracy & learning",
            headerLink: ("Open Dictionary", { selection.request(.dictionary) })
        ) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    learningFigure(learning.added, "words you added")
                    learningFigure(learning.learned, "learned from your edits")
                    learningFigure(learning.automatic, "found in your dictations")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, VeloraSpacing.m)
                GroupDivider()
                VStack(alignment: .leading, spacing: 7) {
                    if notes.isEmpty {
                        learningNote("Velora learns the names and terms you use as you dictate and correct.")
                    }
                    ForEach(notes, id: \.self) { note in
                        learningNote(note)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, VeloraSpacing.m)
                Spacer(minLength: 0)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func learningFigure(_ count: Int, _ label: String) -> some View {
        StatsFigure(value: HistoryJournal.grouped(count), label: label)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func learningNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink2)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Share

    /// The live card for the picked range beside Copy Image, Save PNG… and
    /// Share…. The preview is the exported view itself, scaled down.
    private var shareCard: some View {
        GroupCard(header: "Share your stats", headerCaption: "\(vm.range.sharePeriod.rawValue) · 1200 × 630 PNG") {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: VeloraSpacing.xl + 4) {
                    sharePreview
                    shareActions
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: VeloraSpacing.l) {
                    sharePreview
                    shareActions
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(VeloraSpacing.l)
        }
    }

    private var sharePreview: some View {
        let size = StatsShareCardView.size
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return StatsShareCardView(card: vm.shareCard, theme: theme)
            .scaleEffect(Self.previewScale, anchor: .topLeading)
            .frame(
                width: size.width * Self.previewScale, height: size.height * Self.previewScale,
                alignment: .topLeading)
            .clipShape(shape)
            .overlay(shape.strokeBorder(VeloraPanel.hairlineStrong, lineWidth: 1))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 12, y: 5)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Stats card preview")
            .accessibilityValue(vm.shareCard.renderedStrings.joined(separator: ", "))
    }

    private var shareActions: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                Text("A card of your numbers")
                    .font(.system(size: 13, weight: .medium))
                Text("Only totals go on it. Never your words, app names or contacts.")
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraPanel.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: VeloraSpacing.s) {
                Button(action: copyImage) {
                    VeloraConfirmLabel("Copy Image", done: "Copied", symbol: "doc.on.doc", confirmed: copied)
                }
                .buttonStyle(.capsule)
                Button(action: saveImage) {
                    Label("Save PNG…", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.capsule)
                StatsShareLink(card: vm.shareCard, theme: theme) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.capsule)
            }
            .labelStyle(.titleAndIcon)
            if let exportError {
                Text(exportError)
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraStatus.warningText)
            }
        }
        .frame(minWidth: 300, maxWidth: 380, alignment: .leading)
    }

    private func copyImage() {
        guard StatsShareExport.copy(vm.shareCard, theme: theme) else {
            exportError = "Velora could not copy the image."
            return
        }
        exportError = nil
        copied = true
        copyGeneration += 1
        let generation = copyGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copiedFlash) {
            // A second Copy restarts the flash rather than cutting it short.
            if copyGeneration == generation { copied = false }
        }
    }

    private func saveImage() {
        exportError = StatsShareExport.save(vm.shareCard, theme: theme, fileName: vm.range.exportFileName)
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            Spacer()
            SerifHeadline("No stats yet")
            Text("Dictate a few times and your words, speed and streaks appear here. Everything stays on this Mac.")
                .font(.system(size: 13))
                .foregroundStyle(VeloraPanel.ink2)
                .frame(maxWidth: 380, alignment: .leading)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
