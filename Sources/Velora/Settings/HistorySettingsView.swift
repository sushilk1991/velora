import AppKit
import AVFoundation
import Combine
import SwiftUI

extension Notification.Name {
    static let veloraHistoryRevealRequested = Notification.Name("VeloraHistoryRevealRequested")
}

enum HistoryClearPolicy {
    static let confirmationMessage =
        "This permanently deletes every saved transcript and its archived audio. This can't be undone."
}

/// Backs the History tab: a paged, searchable view over `HistoryStore` plus the
/// live `reprocess` round-trip. Owns audio playback and reprocess-in-flight
/// state. Main-thread only (all mutation happens from SwiftUI / notifications).
final class HistoryViewModel: ObservableObject {
    /// Rows loaded so far (newest first), grown by `loadMore`.
    @Published var records: [DictationRecord] = []
    @Published var searchText: String = ""
    /// App name the journal is narrowed to; nil shows every app.
    @Published var appFilter: String?
    /// The one entry open in place (the journal expands a single row at a time).
    @Published var expandedID: Int64?
    /// Row ids currently awaiting a `reprocessed` reply (spinner on the row).
    @Published var inFlight: Set<Int64> = []
    /// Row ids whose last reprocess failed or timed out (brief inline notice).
    @Published var failed: Set<Int64> = []
    /// Basename of the clip currently playing, if any.
    @Published var playing: String?
    @Published private(set) var hasMore = false
    @Published private(set) var isEmpty = false
    /// Distinct app names seen in the store, most frequent first (feeds the
    /// "All apps" popup). Bounded by `summaryScanCap` rows.
    @Published private(set) var appNames: [String] = []
    /// Dictations since the start of the current calendar month (footer).
    @Published private(set) var monthCount = 0
    /// Every mode the Modes pane lists, Default first: the Reprocess menu.
    @Published private(set) var modeNames: [String] = []

    private let history: HistoryStore
    private weak var supervisor: EngineSupervisor?
    private let textFormatter: TextFormattingClient
    private var reprocessSnapshots: [Int64: DictationRecord] = [:]
    private var reprocessObserver: NSObjectProtocol?
    private var searchObserver: AnyCancellable?
    private var player: ArchivedClipPlayer?
    /// Per-row reprocess generation: a later request invalidates an earlier
    /// request's timeout so it can't clear the fresh in-flight state.
    private var reprocessGen: [Int64: Int] = [:]
    /// Monotonic playback token so a stale end-timer can't stop a later replay.
    private var playGeneration = 0
    /// Summary scans race the user's edits; only the newest scan may land.
    private var summaryGeneration = 0
    /// An entry another surface asked to open (the pill's recent rows, the
    /// menu's Reformat Last as…). The pane rebuilds this model on every
    /// visit, so the request is static and one-shot.
    private static var pendingReveal: Int64?
    private static var pendingReformat: (Int64, String)?

    static func requestReformat(_ id: Int64, mode: String) {
        pendingReformat = (id, mode)
        requestReveal(id)
    }

    static func consumeReformat(_ id: Int64) -> String? {
        guard pendingReformat?.0 == id else { return nil }
        defer { pendingReformat = nil }
        return pendingReformat?.1
    }

    private static let pageSize = 50
    /// Most rows the app-name / month-count scan reads (newest first) so a
    /// huge history can't stream entirely into memory.
    private static let summaryScanCap = 5_000
    /// How long to wait for a reprocess reply before showing "failed". Stable
    /// failures arrive immediately; this is the final defense for disconnects.
    private static let reprocessTimeout: TimeInterval = 90
    /// Keystroke debounce before the search re-queries the store.
    private static let searchDebounce: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(150)

    init(
        history: HistoryStore, supervisor: EngineSupervisor?,
        modesDirectory: URL = AppConfig.modesDirectory
    ) {
        self.history = history
        self.supervisor = supervisor
        textFormatter = TextFormattingClient(supervisor: supervisor)
        modeNames = Self.modeNames(in: modesDirectory)
        reprocessObserver = NotificationCenter.default.addObserver(
            forName: .veloraEngineReprocessed, object: nil, queue: .main
        ) { [weak self] note in
            if case let .reprocessed(
                id, _, raw, text, mode, _, sttMs, cleanupMs, cleanupApplied,
                cleanupWallMs
            )? =
                note.object as? EngineEvent {
                self?.applyReprocessed(
                    id: id, raw: raw, text: text, mode: mode,
                    sttMs: sttMs, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied, cleanupWallMs: cleanupWallMs)
            } else if case let .reprocessFailed(id, _, _)? = note.object as? EngineEvent {
                self?.applyReprocessFailed(id: id)
            }
        }
        // The search box lives in the pane header (a separate view from the
        // journal), so the model itself reacts to typing rather than either
        // view owning an `onChange`.
        searchObserver = $searchText
            .dropFirst()
            .removeDuplicates()
            .debounce(for: Self.searchDebounce, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
        reload()
        refreshSummary()
    }

    deinit {
        if let reprocessObserver { NotificationCenter.default.removeObserver(reprocessObserver) }
    }

    // MARK: - Loading

    /// The Modes pane's list (built-ins plus saved files), Default first,
    /// then alphabetical.
    private static func modeNames(in directory: URL) -> [String] {
        let names = Set(Mode.loadAll(from: directory).map(\.name))
        let rest = names.subtracting([Mode.defaultName]).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return [Mode.defaultName] + rest
    }

    /// Asks the next History pane to open `id` expanded.
    static func requestReveal(_ id: Int64) {
        pendingReveal = id
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .veloraHistoryRevealRequested, object: nil)
        }
    }

    /// Opens the requested entry once, after the pane's first reload (which
    /// collapses everything). A request for a row no longer loaded lapses.
    func revealPending() {
        guard let id = Self.pendingReveal else {
            return
        }
        Self.pendingReveal = nil
        if records.contains(where: { $0.id == id }) {
            expandedID = id
        }
    }

    /// Reloads the first page for the current search term.
    func reload() {
        if let playing, let url = AppConfig.archivedAudioURL(name: playing),
           !FileManager.default.fileExists(atPath: url.path) { stopPlayback() }
        let term = searchText
        records = history.page(limit: Self.pageSize, offset: 0, search: term)
        hasMore = records.count == Self.pageSize
        isEmpty = records.isEmpty
        expandedID = nil
        fillFilteredPage()
    }

    /// Appends the next page when the list scrolls to the bottom. With an
    /// app filter on, a page that adds no visible row would leave the last
    /// visible row (and its `onAppear` trigger) unchanged, so keep paging
    /// until something new shows or the store runs dry (bounded).
    func loadMore() {
        guard hasMore else { return }
        let visibleBefore = visibleRecords.count
        var rounds = 0
        repeat {
            appendPage()
            rounds += 1
        } while appFilter != nil && hasMore && visibleRecords.count == visibleBefore
            && rounds < Self.summaryScanCap / Self.pageSize
    }

    private func appendPage() {
        let next = history.page(limit: Self.pageSize, offset: records.count, search: searchText)
        records.append(contentsOf: next)
        hasMore = next.count == Self.pageSize
    }

    /// The loaded rows narrowed to `appFilter`. The store has no app column
    /// filter, so the narrowing is client-side over the loaded pages.
    var visibleRecords: [DictationRecord] {
        guard let appFilter else { return records }
        return records.filter { $0.appName == appFilter }
    }

    /// Keeps loading pages until the app-filtered view shows at least one
    /// page's worth of rows (or the store runs dry), so picking a rarely used
    /// app doesn't leave the journal blank with more rows still unloaded.
    ///
    ///     loaded:  [S S S M S S ... ]  filter = M
    ///     visible: [      M         ]  → loadMore until ≥ pageSize or !hasMore
    func fillFilteredPage() {
        guard appFilter != nil else { return }
        var rounds = 0
        while hasMore, visibleRecords.count < Self.pageSize, rounds < Self.summaryScanCap / Self.pageSize {
            appendPage()
            rounds += 1
        }
    }

    /// Recomputes the popup's app names and the footer's month count from a
    /// bounded newest-first scan, off the main thread.
    func refreshSummary() {
        summaryGeneration += 1
        let generation = summaryGeneration
        let store = history
        let monthStart = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = Self.scanSummary(store: store, monthStart: monthStart)
            DispatchQueue.main.async {
                guard let self, self.summaryGeneration == generation else { return }
                self.appNames = summary.appNames
                self.monthCount = summary.monthCount
                if let appFilter = self.appFilter, !summary.appNames.contains(appFilter) {
                    self.appFilter = nil
                }
            }
        }
    }

    private struct Summary {
        var appNames: [String] = []
        var monthCount = 0
    }

    private static func scanSummary(store: HistoryStore, monthStart: Date) -> Summary {
        var frequency: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        var monthCount = 0
        var offset = 0
        while offset < summaryScanCap {
            let page = store.page(limit: pageSize, offset: offset, search: nil)
            for record in page {
                if record.timestamp >= monthStart { monthCount += 1 }
                guard let app = record.appName, !app.isEmpty else { continue }
                frequency[app, default: 0] += 1
                if firstSeen[app] == nil { firstSeen[app] = offset }
            }
            offset += page.count
            if page.count < pageSize { break }
        }
        // Most used first; ties fall back to most recently seen.
        let names = frequency.keys.sorted {
            let (a, b) = (frequency[$0] ?? 0, frequency[$1] ?? 0)
            if a != b { return a > b }
            return (firstSeen[$0] ?? 0) < (firstSeen[$1] ?? 0)
        }
        return Summary(appNames: names, monthCount: monthCount)
    }

    // MARK: - Row actions

    /// Copies the text the open entry shows: the saved text, or what was
    /// heard while "As heard" is open.
    func copy(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Puts the text back on the clipboard and pastes it into the app it came
    /// from (best effort — needs Accessibility, degrades to a plain copy).
    func pasteAgain(_ record: DictationRecord) {
        TextInserter.insertAgain(record)
    }

    /// Saves a user-edited transcript. The quality verdict about the original
    /// insertion described the old text, so the store clears it.
    func saveEdit(_ record: DictationRecord, newText: String, completion: @escaping (Bool) -> Void) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion(false); return }
        guard trimmed != record.final else {
            completion(history.record(id: record.id)?.transcriptRevision == record.transcriptRevision)
            return
        }
        let store = history
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let saved = store.updateFinal(expected: record, final: trimmed)
            let refreshed = saved ? store.record(id: record.id) : nil
            DispatchQueue.main.async {
                if let refreshed, let self,
                   let index = self.records.firstIndex(where: { $0.id == record.id }) {
                    self.records[index] = refreshed
                }
                completion(saved)
            }
        }
    }

    @discardableResult
    func formatText(_ record: DictationRecord, mode: String,
                    completion: @escaping (Result<TextFormattingResult, TextFormattingFailure>) -> Void) -> String? {
        textFormatter.format(record.raw.isEmpty ? record.final : record.raw,
            modeName: mode, bundleID: record.targetBundleID, appName: record.targetAppName,
            completion: completion)
    }

    func cancelFormat(_ id: String) { textFormatter.cancel(id) }

    func undoEdit(_ record: DictationRecord) {
        guard history.undoFinal(expected: record), let refreshed = history.record(id: record.id),
              let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index] = refreshed
    }

    func delete(_ record: DictationRecord) {
        reprocessSnapshots.removeValue(forKey: record.id)
        inFlight.remove(record.id)
        reprocessGen[record.id] = (reprocessGen[record.id] ?? 0) + 1
        history.delete(id: record.id)
        records.removeAll { $0.id == record.id }
        isEmpty = records.isEmpty
        if expandedID == record.id { expandedID = nil }
        refreshSummary()
    }

    func clearAll() {
        stopPlayback()
        reprocessSnapshots.removeAll()
        inFlight.removeAll()
        history.deleteAll()
        records = []
        hasMore = false
        isEmpty = true
        expandedID = nil
        refreshSummary()
    }

    // MARK: - Reprocess

    /// Reprocesses a row. `sttModel`/`mode` are the user's explicit menu picks;
    /// nil means "reuse the original". The record's full context is always sent
    /// so the engine reproduces the same formatting (a speech-model-only
    /// reprocess must not silently fall back to the Default mode).
    func reprocess(_ record: DictationRecord, sttModel: String?, mode: String?) {
        guard let audio = record.audioPath else { return }
        let id = record.id
        let gen = (reprocessGen[id] ?? 0) + 1
        reprocessGen[id] = gen
        failed.remove(id)
        inFlight.insert(id)
        let requestID = UUID().uuidString
        if StorageRetention.shared.isConfigured { StorageRetention.shared.protectClip(audio, owner: requestID) }
        reprocessSnapshots[id] = record
        var command = reprocessCommand(record: record, audio: audio, sttModel: sttModel, mode: mode)
        command["request_id"] = requestID
        supervisor?.send(command)

        // A stable failure normally clears this immediately; retain a timeout
        // for a process crash or dropped control connection.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reprocessTimeout) { [weak self] in
            guard let self, self.reprocessGen[id] == gen, self.inFlight.contains(id) else { return }
            self.inFlight.remove(id)
            self.reprocessSnapshots.removeValue(forKey: id)
            self.failed.insert(id)
        }
    }

    private func reprocessCommand(
        record: DictationRecord, audio: String, sttModel: String?, mode: String?
    ) -> [String: Any] {
        var command: [String: Any] = ["cmd": "reprocess", "audio": audio, "id": record.id]
        if let sttModel { command["stt_model"] = sttModel }
        // Preserve the original mode unless the user explicitly picked another,
        // plus the app context that drives auto mode selection.
        if let effectiveMode = mode ?? record.mode { command["mode"] = effectiveMode }
        if let bundleID = record.targetBundleID { command["bundle_id"] = bundleID }
        if let appName = record.targetAppName { command["app_name"] = appName }
        return command
    }

    private func applyReprocessed(
        id: Int64?, raw: String, text: String, mode: String?,
        sttMs: Int, cleanupMs: Int, cleanupApplied: Bool, cleanupWallMs: Int?
    ) {
        guard let id, inFlight.contains(id), let snapshot = reprocessSnapshots.removeValue(forKey: id)
        else { return }
        let saved = history.updateAfterReprocess(
            id: id, raw: raw, final: text, mode: mode,
            sttMs: sttMs, cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs, expected: snapshot)
        if let refreshed = history.record(id: id),
           let index = records.firstIndex(where: { $0.id == id }) {
            records[index] = refreshed
        }
        // A later request supersedes this reply's pending timeout.
        reprocessGen[id] = (reprocessGen[id] ?? 0) + 1
        inFlight.remove(id)
        if saved { failed.remove(id) } else { failed.insert(id) }
    }

    private func applyReprocessFailed(id: Int64?) {
        guard let id, inFlight.contains(id) else { return }
        reprocessSnapshots.removeValue(forKey: id)
        reprocessGen[id] = (reprocessGen[id] ?? 0) + 1
        inFlight.remove(id)
        failed.insert(id)
    }

    // MARK: - Audio playback

    /// Whether the archived clip for this record exists on disk.
    func canPlay(_ record: DictationRecord) -> Bool {
        guard let name = record.audioPath,
              let url = AppConfig.archivedAudioURL(name: name) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func togglePlayback(_ record: DictationRecord) {
        guard let name = record.audioPath,
              let url = AppConfig.archivedAudioURL(name: name) else { return }
        if playing == name { stopPlayback(); return }
        stopPlayback()
        guard let player = ArchivedClipPlayer(url: url) else { return }
        self.player = player
        playing = name
        player.play()
        // Poll for natural end (a delegate would need @objc conformance on the
        // model; a lightweight timer keeps this file self-contained). Capture the
        // playback generation so a stale timer can't stop a later replay — even
        // of the same clip basename.
        playGeneration += 1
        let generation = playGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + player.duration + 0.1) { [weak self] in
            guard let self, self.playGeneration == generation else { return }
            self.stopPlayback()
        }
    }

    private func stopPlayback() {
        // Bump the generation so any in-flight end-timer is invalidated.
        playGeneration += 1
        player?.stop()
        player = nil
        playing = nil
    }

}

// MARK: - Journal maths (pure, selftested)

/// Pure helpers behind the journal: day headings, per-day and per-entry meta
/// lines, and the footer's retention phrase. No SwiftUI, so the selftest can
/// pin the wording against fixed dates.
enum HistoryJournal {
    /// Rows the mono typeface applies to: terminal and code modes.
    private static let codeModeMarkers = ["code", "terminal", "shell"]

    /// "Today", "Yesterday", or the weekday date ("Monday 1 September").
    static let todayLabel = "Today"

    static func dayLabel(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return todayLabel }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return weekdayFormatter.string(from: date)
    }

    /// Stable key so records land in one bucket per local calendar day.
    static func dayKey(for date: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: date)
    }

    /// "26 dictations · 2,217 words · 14 min".
    static func dayMeta(count: Int, words: Int, durationMs: Int) -> String {
        var parts = [plural(count, "dictation"), plural(words, "word")]
        if durationMs > 0 { parts.append(spoken(ms: durationMs)) }
        return parts.joined(separator: " · ")
    }

    /// "Default · 33 words · 15.8 s". A row with no text says so instead,
    /// since its numbers would describe nothing. Latency stays in Stats.
    static func entryMeta(_ record: DictationRecord) -> String {
        guard hasTranscript(record) else { return entryDetail(record) }
        return [modeName(record.mode), entryDetail(record)].joined(separator: " · ")
    }

    /// "33 words · 15.8 s", the part of `entryMeta` after the mode tag.
    static func entryDetail(_ record: DictationRecord) -> String {
        guard hasTranscript(record) else { return "Needs reprocessing" }
        var parts: [String] = [plural(wordCount(record.final), "word")]
        if record.durationMs > 0 {
            parts.append(String(format: "%.1f s", Double(record.durationMs) / 1000))
        }
        return parts.joined(separator: " · ")
    }

    static func gapNote(_ record: DictationRecord) -> String? {
        guard record.failedWindowCount > 0 else { return nil }
        let seconds = Int(ceil(record.failedWindowS))
        let note = "Part of this dictation couldn't be transcribed (\(seconds) seconds)."
        return record.audioPath == nil ? note : note + " Retry from saved audio."
    }

    /// Mode label shown in meta lines: the stored name, "Default" when unset.
    static func modeName(_ mode: String?) -> String {
        guard let mode, !mode.isEmpty else { return "Default" }
        return mode.prefix(1).uppercased() + mode.dropFirst()
    }

    static func isCodeMode(_ mode: String?) -> Bool {
        guard let mode = mode?.lowercased() else { return false }
        return codeModeMarkers.contains { mode.contains($0) }
    }

    static func hasTranscript(_ record: DictationRecord) -> Bool {
        !record.final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Raw is worth showing only when cleanup actually changed something.
    static func hasDistinctRaw(_ record: DictationRecord) -> Bool {
        let raw = record.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !raw.isEmpty && raw != record.final.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whitespace-separated token count, the same estimate the store's SQL uses.
    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// "<N> this month · audio kept for 6 months". The retention clause is
    /// dropped when clips aren't kept at all.
    static func footer(monthCount: Int, retentionDays: Double) -> String {
        var parts = ["\(grouped(monthCount)) this month"]
        if let kept = retentionPhrase(days: retentionDays) {
            parts.append("audio kept for " + kept)
        }
        return parts.joined(separator: " · ")
    }

    /// Whole years / months when the window divides evenly, else days.
    static func retentionPhrase(days: Double) -> String? {
        let whole = Int(days.rounded())
        guard whole > 0 else { return nil }
        if whole % 365 == 0 { return plural(whole / 365, "year") }
        if whole % 30 == 0 { return plural(whole / 30, "month") }
        return plural(whole, "day")
    }

    /// "1 h 5 min", "14 min", "48 s".
    static func spoken(ms: Int) -> String {
        let seconds = ms / 1000
        if seconds < 60 { return "\(seconds) s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(rest) min"
    }

    /// "640 ms" under a second, "0.9 s" above.
    static func latency(ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }

    static func plural(_ n: Int, _ noun: String) -> String {
        "\(grouped(n)) \(noun)\(n == 1 ? "" : "s")"
    }

    static func grouped(_ n: Int) -> String {
        groupedFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private static let groupedFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
        return f
    }()

    /// The journal's time gutter in the reader's hour cycle: "13:21" or
    /// "1:21 PM".
    static func time(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }

    static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
}

/// App icons rasterized as 64 px (@2x) CGImage bitmaps and cached by bundle
/// id / app name. Drawing raw `NSWorkspace` `NSImage`s directly inside clipped
/// SwiftUI views or offscreen snapshots can render blank; plain bitmaps render
/// identically live and offscreen.
private enum AppIconLookup {
    private static let pixels = 64
    private static var cache: [String: CGImage?] = [:]

    static func icon(for bundleID: String?, appName: String? = nil) -> CGImage? {
        let key = (bundleID?.isEmpty == false ? bundleID! : "") + "|" + (appName ?? "")
        if key == "|" { return nil }
        if let cached = cache[key] { return cached }

        let resolved = resolveNSImage(bundleID: bundleID, appName: appName).flatMap(rasterize)
        cache[key] = resolved
        return resolved
    }

    private static func resolveNSImage(bundleID: String?, appName: String?) -> NSImage? {
        if let bundleID, !bundleID.isEmpty {
            if bundleID == DictationRecord.ownBundleID {
                return VeloraAppInfo.icon
            }
            if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
               let icon = running.icon {
                return icon
            }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }

        if let appName, !appName.isEmpty {
            if appName == DictationRecord.ownAppName {
                return VeloraAppInfo.icon
            }
            if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }),
               let icon = running.icon {
                return icon
            }
            let candidates = [
                "/Applications/\(appName).app",
                "/System/Applications/\(appName).app",
                "/System/Applications/Utilities/\(appName).app",
                (NSHomeDirectory() as NSString).appendingPathComponent("Applications/\(appName).app"),
            ]
            for path in candidates where FileManager.default.fileExists(atPath: path) {
                return NSWorkspace.shared.icon(forFile: path)
            }
        }

        return nil
    }

    private static func rasterize(_ image: NSImage) -> CGImage? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        // Reject completely transparent bitmaps (e.g. if IconServices fails or
        // an app bundle's icon is unreadable) so callers fall back cleanly.
        guard let data = bitmap.bitmapData else { return nil }
        let byteCount = bitmap.bytesPerRow * bitmap.pixelsHigh
        var visible = false
        var offset = 3
        while offset < byteCount {
            if data[offset] > 8 {
                visible = true
                break
            }
            offset += 4
        }
        return visible ? bitmap.cgImage : nil
    }
}

/// An app's icon at `side`, falling back to a crisp initial/waveform tile when
/// the app isn't installed or its icon can't be read.
struct AppIconView: View {
    let bundleID: String?
    var appName: String? = nil
    let side: CGFloat

    private var fallbackInitial: String? {
        guard let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines),
              let first = name.first, first.isLetter || first.isNumber
        else { return nil }
        return String(first).uppercased()
    }

    var body: some View {
        if let icon = AppIconLookup.icon(for: bundleID, appName: appName) {
            Image(decorative: icon, scale: 2)
                .resizable()
                .interpolation(.high)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
                .accessibilityHidden(true)
        } else {
            Group {
                if let initial = fallbackInitial {
                    Text(initial)
                        .font(.system(size: side * 0.46, weight: .semibold, design: .rounded))
                        .foregroundStyle(VeloraBrand.accent)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: side * 0.46, weight: .semibold))
                        .foregroundStyle(VeloraBrand.accent)
                }
            }
            .frame(width: side, height: side)
            .background(
                RoundedRectangle(cornerRadius: side * 0.22, style: .continuous)
                    .fill(VeloraBrand.accent.opacity(0.12)))
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Header controls

/// The History pane's title-row controls: a 240 pt search box and the
/// "All Apps" chooser. The shell places this beside its `PaneHeader`.
struct HistoryHeaderControls: View {
    @ObservedObject var viewModel: HistoryViewModel

    private static let searchWidth: CGFloat = 240
    private static let allApps = "All Apps"

    var body: some View {
        HStack(spacing: VeloraSpacing.s) {
            SettingsSearchBox(prompt: "Search what you said", query: $viewModel.searchText)
                .frame(width: Self.searchWidth)
            // The shared capsule chooser; it brings its own capsule,
            // tooltip and VoiceOver label, and checks the current app.
            CapsuleOptionMenu(
                "Filter by app", value: viewModel.appFilter ?? Self.allApps,
                selection: $viewModel.appFilter,
                items: [CapsuleMenuItem(String?.none, title: Self.allApps)]
                    + viewModel.appNames.enumerated().map { index, name in
                        CapsuleMenuItem(String?.some(name), title: name, separatorBefore: index == 0)
                    })
            .onChange(of: viewModel.appFilter) { viewModel.fillFilteredPage() }
        }
    }
}

// MARK: - Pane

/// The journal: one running page of dictations grouped by day, newest
/// first, 720 pt wide and centred. The shell draws the title and
/// `HistoryHeaderControls` above it.
///
///     Today.        26 dictations · 2,217 words · 14 min
///     13:21  ▣ Slack   Default · 33 words · 15.8 s
///            Final text of the dictation …
///     13:04  ▣ Notes   Note · 120 words · 48.0 s
///            …
///     Yesterday.    …
struct HistorySettingsView: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var vm: HistoryViewModel
    @State private var showClearConfirm = false

    /// Generous reading width that fills normal windows cleanly (matching
    /// Dictionary and Modes) while staying comfortable on ultra-wide displays.
    private static let columnWidth: CGFloat = 1040
    private static let daySpacing: CGFloat = 24
    private static let entrySpacing: CGFloat = 8

    /// Shell entry point: the window owns one view model shared with
    /// `HistoryHeaderControls`.
    init(model: SettingsModel, viewModel: HistoryViewModel) {
        self.model = model
        _vm = StateObject(wrappedValue: viewModel)
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onReceive(NotificationCenter.default.publisher(for: .veloraHistoryRevealRequested)) { _ in
                vm.revealPending()
            }
            .onReceive(NotificationCenter.default.publisher(for: .veloraHistoryChanged)) { _ in
                vm.reload()
                vm.refreshSummary()
            }
            .onAppear {
                model.requestStatus()
                vm.reload()  // fresh rows every time the tab appears
                vm.revealPending()  // after the reload, which collapses rows
                vm.refreshSummary()
            }
    }

    @ViewBuilder
    private var content: some View {
        if vm.isEmpty || (vm.appFilter != nil && vm.visibleRecords.isEmpty && !vm.hasMore) {
            emptyState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Self.daySpacing) {
                    ForEach(days, id: \.key) { day in
                        daySection(day)
                    }
                    if vm.hasMore {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                    }
                    footer
                }
                .frame(maxWidth: Self.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, VeloraSpacing.xl)
                .background(OverlayScrollStyle())
            }
        }
    }

    // MARK: Day sections

    private struct JournalDay {
        let key: Date
        let label: String
        var records: [DictationRecord]

        var meta: String {
            HistoryJournal.dayMeta(
                count: records.count,
                words: records.reduce(0) { $0 + HistoryJournal.wordCount($1.final) },
                durationMs: records.reduce(0) { $0 + $1.durationMs })
        }
    }

    /// Groups the visible rows (already newest-first) by local day,
    /// preserving order.
    private var days: [JournalDay] {
        var result: [JournalDay] = []
        var index: [Date: Int] = [:]
        for record in vm.visibleRecords {
            let key = HistoryJournal.dayKey(for: record.timestamp)
            if let i = index[key] {
                result[i].records.append(record)
                continue
            }
            index[key] = result.count
            result.append(JournalDay(
                key: key, label: HistoryJournal.dayLabel(for: record.timestamp),
                records: [record]))
        }
        return result
    }

    private func daySection(_ day: JournalDay) -> some View {
        VStack(alignment: .leading, spacing: Self.entrySpacing) {
            HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                Text(day.label)
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(day.meta)
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraPanel.ink2)
                    .monospacedDigit()
            }
            .padding(.horizontal, 2)
            // One card per day; rows divide on hairlines, edge to edge.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(day.records.enumerated()), id: \.element.id) { index, record in
                    if index > 0 {
                        GroupDivider()
                    }
                    JournalEntry(
                        record: record,
                        expanded: vm.expandedID == record.id,
                        isPlaying: record.audioPath != nil && vm.playing == record.audioPath,
                        isReprocessing: vm.inFlight.contains(record.id),
                        reprocessFailed: vm.failed.contains(record.id),
                        hasAudio: vm.canPlay(record),
                        sttModels: model.sttEngineModels,
                        onToggle: { toggle(record) },
                        onCopy: { vm.copy($0) },
                        onPaste: { vm.pasteAgain(record) },
                        onEdit: { snapshot, text, completion in vm.saveEdit(snapshot, newText: text, completion: completion) },
                        onUndo: { vm.undoEdit(record) },
                        onFormat: { snapshot, mode, completion in vm.formatText(snapshot, mode: mode, completion: completion) },
                        onCancelFormat: vm.cancelFormat,
                        dictionary: model.dictionary,
                        onReprocess: { stt, mode in vm.reprocess(record, sttModel: stt, mode: mode) },
                        onPlay: { vm.togglePlayback(record) },
                        onDelete: { vm.delete(record) },
                        modeNames: vm.modeNames)
                        .id("\(record.id)-\(vm.expandedID == record.id)")
                        .onAppear {
                            if record.id == vm.visibleRecords.last?.id { vm.loadMore() }
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
            .veloraCard()
        }
    }

    private func toggle(_ record: DictationRecord) {
        withAnimation(VeloraMotion.standard) {
            vm.expandedID = vm.expandedID == record.id ? nil : record.id
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: VeloraSpacing.xs) {
            Text(HistoryJournal.footer(
                monthCount: vm.monthCount, retentionDays: model.audioRetentionDays))
            Text("·")
            Button("Delete All…") { showClearConfirm = true }
                .buttonStyle(.plain)
                .foregroundStyle(VeloraBrand.link)
                .confirmationDialog(
                    "Delete all dictation history?", isPresented: $showClearConfirm
                ) {
                    Button("Delete All History", role: .destructive) { vm.clearAll() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(HistoryClearPolicy.confirmationMessage)
                }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, VeloraSpacing.m)
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            Spacer()
            SerifHeadline(vm.searchText.isEmpty && vm.appFilter == nil ? "Nothing yet" : "No matches")
            Text(vm.searchText.isEmpty && vm.appFilter == nil
                 ? "Your dictations show up here. Everything stays on this Mac."
                 : "Try a different search or app.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: Self.columnWidth, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Journal entry

/// "Save as example for <mode>": the dictation's raw transcript and final
/// text become one example in the mode it used, through the Modes pane's own
/// stamp-guarded save.
enum HistoryExample: Equatable {
    case saved(mode: String)
    case failed(String)

    /// Nil when the dictation names no mode or has no text to learn from.
    static func save(_ record: DictationRecord, in directory: URL = AppConfig.modesDirectory) -> HistoryExample? {
        guard let mode = exampleMode(record) else { return nil }
        switch ModesViewModel.appendExample(
            said: record.raw, wanted: record.final, toMode: mode, in: directory) {
        case .success: return .saved(mode: mode)
        case .failure(let error): return .failed(error.localizedDescription)
        }
    }

    /// The mode the menu item names, when the entry can offer it.
    static func exampleMode(_ record: DictationRecord) -> String? {
        guard let mode = record.mode, !mode.isEmpty,
              !record.raw.isEmpty, !record.final.isEmpty else { return nil }
        return mode
    }

    var message: String {
        switch self {
        case .saved(let mode): return "Saved as an example for \(mode)."
        case .failed(let reason): return reason
        }
    }
}

/// What the open entry's inline "Retry in mode" is doing.
enum HistoryRetry: Equatable {
    case idle
    case working(mode: String)
    case result(mode: String, text: String)
    case failed(String)
}

/// One dictation in the journal, a row of its day's card. Collapsed: the
/// app's real icon, the bold app name, the mode as a tag, the counts, the
/// time, and two lines of the final text, with a hover fill so the click to
/// expand is discoverable. Expanded (one at a time): the full text, an "As
/// heard" disclosure and the action pills, inside the same card. Fix edits
/// the text in place; Retry in mode formats the saved words and offers Keep
/// or Undo. Clicking the header collapses it.
///
///     ▣ Slack  [DEFAULT] 33 words · 15.8 s                13:21
///     Final text, two lines at most …
///     ───────────────────────────────────────────────────────
///     ▣ Notes  [NOTE] 120 words · 48.0 s                  13:04
///     Full final text …
///     ▸ As heard
///     (Copy) (Retry in mode ▾) (Fix) (Play) (⋯)               (🗑)
private struct JournalEntry: View {
    let record: DictationRecord
    let expanded: Bool
    let isPlaying: Bool
    let isReprocessing: Bool
    let reprocessFailed: Bool
    let hasAudio: Bool
    let sttModels: [EngineModel]
    let onToggle: () -> Void
    let onCopy: (String) -> Void
    let onPaste: () -> Void
    let onEdit: (DictationRecord, String, @escaping (Bool) -> Void) -> Void
    let onUndo: () -> Void
    let onFormat: (DictationRecord, String, @escaping (Result<TextFormattingResult, TextFormattingFailure>) -> Void) -> String?
    let onCancelFormat: (String) -> Void
    let dictionary: DictionaryRepository
    let onReprocess: (_ sttModel: String?, _ mode: String?) -> Void
    let onPlay: () -> Void
    let onDelete: () -> Void
    /// Every mode the Modes pane lists (Retry in mode).
    let modeNames: [String]

    @State private var copied = false
    @State private var editing = false
    @State private var editSnapshot: DictationRecord?
    @State private var retry = HistoryRetry.idle
    @State private var retryRequestID: String?
    @State private var retryGeneration = 0
    @State private var rememberedSpellings: [DictionaryEntry] = []
    @State private var spellingMessage: String?
    @State private var editDraft = ""
    @State private var editError: String?
    @State private var editSaving = false
    @State private var hovering = false
    @State private var showsRaw = false
    @State private var exampleResult: HistoryExample?
    @State private var confirmingDelete = false

    private static let iconSide: CGFloat = 20
    private static let textSize: CGFloat = 14
    private static let expandedTextSize: CGFloat = 14.5
    private static let codeTextSize: CGFloat = 12.5
    /// Extra leading that lifts the system font's ~1.2 line height to the
    /// journal's 1.45 (14 pt → about 3.5 pt between lines).
    private static let extraLeadingRatio: CGFloat = 0.28
    private static let hoverOpacity = 0.6
    private static let rawTextSize: CGFloat = 12.5
    private static let rawRuleWidth: CGFloat = 2
    private static let copiedFlash: TimeInterval = 1.2

    /// Collapsed rows show this many lines; the open row shows all.
    private static let collapsedLines = 2

    private var isCode: Bool { HistoryJournal.isCodeMode(record.mode) }
    private var hasTranscript: Bool { HistoryJournal.hasTranscript(record) }

    /// The words the card shows: a retry's result while one waits for Keep,
    /// else the saved text.
    private var shownText: String {
        if case .result(_, let text) = retry { return text }
        return record.final
    }

    var body: some View {
        Group {
            if expanded {
                expandedCard
            } else {
                collapsedRow
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .veloraHistoryRevealRequested)) { _ in
            startRequestedRetry()
        }
        .onChange(of: expanded) { _, isExpanded in
            if isExpanded { startRequestedRetry() }
        }
        .onAppear { startRequestedRetry() }
        .onDisappear { cancelRetry() }
    }

    // MARK: Collapsed

    /// The row's first line: the real app icon, the bold app name, the mode
    /// as a tag, the counts, and the time on the trailing edge.
    private var entryHeader: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.s) {
            AppIconView(bundleID: record.bundleID, appName: record.appName, side: Self.iconSide)
            appHeader
            Spacer(minLength: VeloraSpacing.s)
            timeLabel
        }
    }

    private var collapsedRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            entryHeader
            transcript(record.final, size: Self.textSize, lineLimit: Self.collapsedLines, selectable: false)
            if let gap = HistoryJournal.gapNote(record) {
                Text(gap)
                    .font(.caption)
                    .foregroundStyle(VeloraStatus.warningText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? VeloraPanel.selection.opacity(Self.hoverOpacity) : Color.clear)
        .animation(VeloraMotion.quick, value: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onToggle)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Expands the dictation")
    }

    // MARK: Expanded

    /// The open row stays inside its day's card: the same header, the full
    /// text and the action pills, with no card of its own.
    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s + 2) {
            // The open row's header is the way back: a click collapses.
            entryHeader
                .contentShape(Rectangle())
                .onTapGesture(perform: onToggle)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Collapses the dictation")

            if editing {
                editor
            } else {
                transcript(shownText, size: Self.expandedTextSize, lineLimit: nil, selectable: true)
            }

            if let gap = HistoryJournal.gapNote(record) {
                Label(gap, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(VeloraStatus.warningText)
            }

            if HistoryJournal.hasDistinctRaw(record) && !editing {
                rawDisclosure
            }

            if reprocessFailed {
                Label("Reprocess failed. Try again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(VeloraStatus.warningText)
            }

            actionBar
                .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "▸ As heard" toggles the pre-cleanup transcript under the final text.
    /// Closed by default: the cleaned text is the record, the raw is a check.
    private var rawDisclosure: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.xs + 2) {
            Button {
                withAnimation(VeloraMotion.standard) { showsRaw.toggle() }
            } label: {
                HStack(spacing: VeloraSpacing.xs + 1) {
                    Image(systemName: showsRaw ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 10)
                    Text("As heard")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the transcript before cleanup")

            if showsRaw {
                Text(record.raw)
                    .font(.system(size: Self.rawTextSize))
                    .lineSpacing(Self.rawTextSize * Self.extraLeadingRatio)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, VeloraSpacing.m)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: Self.rawRuleWidth / 2)
                            .fill(VeloraPanel.hairline)
                            .frame(width: Self.rawRuleWidth)
                    }
                    .padding(.leading, VeloraSpacing.xs)
            }
        }
    }

    // MARK: Shared pieces

    private var timeLabel: some View {
        Text(HistoryJournal.time(record.timestamp))
            .font(.system(size: 12))
            .monospacedDigit()
            .foregroundStyle(VeloraPanel.ink2)
            .lineLimit(1)
    }

    /// The mode's real name in Title Case, softly tinted with the mode's own
    /// colour; Default stays neutral.
    @ViewBuilder private var modeBadge: some View {
        let name = HistoryJournal.modeName(record.mode)
        VeloraBadge(
            name, tint: name.lowercased() == "default" ? nil : VeloraTileColor.mode(named: name))
    }

    private var appHeader: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.s) {
            Text(record.appName ?? "Unknown app")
                .font(.system(size: 13, weight: .bold))
                .lineLimit(1)
            if hasTranscript {
                modeBadge
            }
            Text(HistoryJournal.entryDetail(record))
                .font(.system(size: 12))
                .foregroundStyle(VeloraPanel.ink2)
                .monospacedDigit()
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(record.appName ?? "Unknown app"), \(HistoryJournal.entryMeta(record))")
    }

    @ViewBuilder
    private func transcript(_ text: String, size: CGFloat, lineLimit: Int?, selectable: Bool) -> some View {
        let pointSize = isCode ? Self.codeTextSize : size
        let shown = Text(hasTranscript ? text : "No transcript. Re-transcribe the saved audio.")
            .font(.system(size: pointSize, design: isCode ? .monospaced : .default))
            .lineSpacing(2.5)
            .foregroundStyle(hasTranscript ? .primary : .secondary)
            .italic(!hasTranscript)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if selectable {
            shown.textSelection(.enabled)
        } else {
            shown
        }
    }

    // MARK: Actions

    /// The capsules for what the card is doing: the usual set, a retry in
    /// flight or waiting on Keep, or the Fix editor's Cancel and Save.
    @ViewBuilder
    private var actionBar: some View {
        if editing {
            editBar
        } else {
            switch retry {
            case .idle, .failed:
                toolbar
            case .working(let mode):
                HStack(spacing: VeloraSpacing.s) {
                    ProgressView().controlSize(.small)
                    Text("Retrying in \(mode)…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Cancel", action: cancelRetry)
                        .buttonStyle(.capsule)
                }
            case .result(let mode, _):
                HStack(spacing: VeloraSpacing.s) {
                    Text("Retried in \(mode)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Undo") { retry = .idle }
                        .buttonStyle(.capsule)
                    Button(editSaving ? "Saving…" : "Keep", action: keepRetry)
                        .buttonStyle(.primaryCapsule)
                        .disabled(editSaving)
                }
            }
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            if case .failed(let message) = retry {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(VeloraStatus.warningText)
            }
            if let exampleResult {
                if case .failed = exampleResult {
                    Label(exampleResult.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(VeloraStatus.warningText)
                } else {
                    Text(exampleResult.message).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: VeloraSpacing.s) {
                if hasTranscript {
                    Button {
                        onCopy(showsRaw && HistoryJournal.hasDistinctRaw(record) ? record.raw : record.final)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copiedFlash) { copied = false }
                    } label: {
                        VeloraConfirmLabel(showsRaw ? "Copy as heard" : "Copy", done: "Copied", confirmed: copied)
                    }
                    .buttonStyle(.capsule)

                    if !modeNames.isEmpty {
                        CapsuleOptionMenu(
                            "Retry in mode",
                            title: "Retry in mode",
                            items: modeNames.map { CapsuleMenuItem($0, title: $0) },
                            selected: record.mode
                        ) { mode in
                            startRetry(mode: mode)
                        }
                    }

                    Button("Fix") { beginFix() }
                        .buttonStyle(.capsule)
                }

                if hasAudio {
                    Button(isPlaying ? "Stop" : "Play", action: onPlay)
                        .buttonStyle(.capsule)
                }

                if isReprocessing {
                    HStack(spacing: VeloraSpacing.xs) {
                        ProgressView().controlSize(.mini)
                        Text("Re-transcribing…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, VeloraSpacing.s)
                    .frame(height: 28)
                } else if hasTranscript || hasAudio {
                    moreMenu
                }

                Spacer(minLength: 0)

                Button {
                    confirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.capsule)
                .help("Delete this transcript permanently")
                .accessibilityLabel("Delete")
                .confirmationDialog("Delete this dictation?", isPresented: $confirmingDelete) {
                    Button("Delete", role: .destructive, action: onDelete)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The transcript and its saved audio are deleted from this Mac. This can't be undone.")
                }
            }
        }
    }

    /// Insert Again, Re-transcribe with another speech model, Save as example
    /// for the entry's mode, and Undo Last Correction while the text has one
    /// to undo.
    private var moreMenu: some View {
        HeaderMenu(actions: "More actions") {
            if hasTranscript {
                ActionMenuItem("Insert Again", action: onPaste)
            }
            if hasAudio {
                ActionMenuItem.submenu("Re-transcribe") {
                    if sttModels.isEmpty {
                        ActionMenuItem("Current Speech Model") { onReprocess(nil, nil) }
                    } else {
                        for model in sttModels {
                            ActionMenuItem(model.displayName) { onReprocess(model.id, nil) }
                        }
                    }
                }
            }
            if let mode = HistoryExample.exampleMode(record) {
                ActionMenuItem(String(format: L10n.text("Save as example for %@"), mode)) {
                    exampleResult = HistoryExample.save(record)
                }
            }
            if record.previousFinal != nil {
                ActionMenuItem("Undo Last Correction", action: onUndo)
            }
        }
    }

    // MARK: Retry in mode

    /// A mode the menu asked for (Reformat Last as…): the next expanded
    /// entry with that request retries in it at once.
    private func startRequestedRetry() {
        guard expanded, let mode = HistoryViewModel.consumeReformat(record.id) else { return }
        startRetry(mode: mode)
    }

    private func startRetry(mode: String) {
        cancelRetry()
        retryGeneration += 1
        let expected = retryGeneration
        retry = .working(mode: mode)
        retryRequestID = onFormat(record, mode) { outcome in
            guard retryGeneration == expected else { return }
            retryRequestID = nil
            switch outcome {
            case .success(let value):
                retry = .result(mode: mode, text: value.text)
            case .failure(let error):
                retry = .failed(error.localizedDescription)
            }
        }
    }

    private func cancelRetry() {
        retryGeneration += 1
        if let retryRequestID { onCancelFormat(retryRequestID) }
        retryRequestID = nil
        if case .working = retry { retry = .idle }
    }

    /// Keep saves the retry's text as the dictation's text, the way a Fix
    /// does, so Undo Last Correction can bring the old words back.
    private func keepRetry() {
        guard case .result(_, let text) = retry, !editSaving else { return }
        editSaving = true
        onEdit(record, text) { saved in
            editSaving = false
            retry = saved ? .idle : .failed("This result changed or was deleted. Reopen the latest one to retry.")
        }
    }

    // MARK: Fix

    private func beginFix() {
        retry = .idle
        editSnapshot = record
        editDraft = record.final
        editError = nil
        spellingMessage = nil
        rememberedSpellings = []
        editing = true
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            TextEditor(text: $editDraft)
                .disabled(editSaving)
                .font(.system(size: Self.expandedTextSize))
                .scrollContentBackground(.hidden)
                .padding(VeloraSpacing.s)
                .veloraWell()
                .frame(minHeight: 110)
            if let editError {
                Text(editError).font(.caption).foregroundStyle(VeloraStatus.warningText)
            }
            spellingSuggestions
        }
    }

    private var editBar: some View {
        HStack(spacing: VeloraSpacing.s) {
            Spacer(minLength: 0)
            Button("Cancel") { editing = false }
                .buttonStyle(.capsule)
                .keyboardShortcut(.cancelAction)
                .disabled(editSaving)
            Button(editSaving ? "Saving…" : "Save") {
                guard !editSaving else { return }
                editSaving = true
                onEdit(editSnapshot ?? record, editDraft) { saved in
                    editSaving = false
                    if saved {
                        editError = nil
                        editing = false
                    } else {
                        editError = "This result may have changed or been deleted. Your draft is still here; copy it or reopen the latest result."
                    }
                }
            }
            .buttonStyle(.primaryCapsule)
            .keyboardShortcut(.defaultAction)
            .disabled(editSaving || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var spellingSuggestions: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
            ForEach(Array(CorrectionDiff.corrections(
                baseline: (editSnapshot ?? record).final, edited: editDraft).prefix(3).enumerated()), id: \.offset) { _, pair in
                Button("Remember spelling: \(pair.wrong) → \(pair.right)") {
                    do {
                        let row = try dictionary.add(writeAs: pair.right, heardAs: pair.wrong)
                        if let receipt = dictionary.document.entry(id: row.id) { rememberedSpellings.append(receipt) }
                        spellingMessage = "Remembered. You can undo this here or remove it in Dictionary."
                    } catch { spellingMessage = error.localizedDescription }
                }
                .buttonStyle(.link)
            }
            if let spellingMessage {
                HStack {
                    Text(spellingMessage).font(.caption).foregroundStyle(.secondary)
                    if let last = rememberedSpellings.last {
                        Button("Undo") {
                            do {
                                let removed = try dictionary.undoAddition(last)
                                rememberedSpellings.removeLast()
                                self.spellingMessage = removed ? "Spelling removed." : "This spelling changed since it was remembered. The newer entry was kept."
                            } catch { self.spellingMessage = error.localizedDescription }
                        }.buttonStyle(.link)
                    }
                }
            }
        }
    }
}
