import Combine
import Foundation

// Full snapshots replace the list; only known schema/enums can enable recovery.
enum DownloadKind: String, Decodable { case stt, cleanup }
enum DownloadPhase: String, Decodable {
    case queued, downloading, verifying, loading, retry_wait, ready, failed
}
enum DownloadResume: String, Decodable {
    case none, partial, completed_files, file_restarted
}
enum DownloadAction: String { case retry = "retry_download", restart = "restart_download" }

struct DownloadError: Decodable, Equatable {
    let category: String
    let code: String
    let message: String
    let retryable: Bool
}

struct ModelDownload: Decodable, Equatable, Identifiable {
    let model: String
    let kind: DownloadKind
    let revision: String?
    let attempt: String
    let state: DownloadPhase
    let bytesReceived: Int64
    let bytesTotal: Int64?
    let retryIndex: Int
    let retryAt: Double?
    let error: DownloadError?
    let resume: DownloadResume
    let retryAllowed: Bool
    let restartAllowed: Bool
    let activeModel: String?

    var id: String { "\(kind.rawValue):\(model)" }
    var fraction: Double? {
        guard state == .downloading, let bytesTotal, bytesTotal > 0 else { return nil }
        return min(1, Double(bytesReceived) / Double(bytesTotal))
    }
}

struct DownloadSnapshot: Decodable, Equatable {
    private static let supportedSchema = 1
    let schema: Int
    let engineID: String
    let sequence: Int64
    let snapshot: Bool
    let downloads: [ModelDownload]

    // Strict decoding rejects a malformed full list, never silently dropping a protected item.
    static func parse(_ object: [String: Any]) -> DownloadSnapshot? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let value = try? decoder.decode(DownloadSnapshot.self, from: data),
              value.schema == supportedSchema, value.snapshot, !value.engineID.isEmpty,
              value.sequence >= 0,
              Set(value.downloads.map(\.id)).count == value.downloads.count,
              value.downloads.allSatisfy({
                  !$0.model.isEmpty && !$0.attempt.isEmpty && $0.bytesReceived >= 0
                      && $0.retryIndex >= 0
              }) else { return nil }
        guard value.downloads.allSatisfy({ item in
            (item.bytesTotal.map { $0 >= item.bytesReceived } ?? true)
                && (item.retryAt.map { $0.isFinite && $0 >= 0 } ?? true)
        }) else { return nil }
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case schema, engineID = "engineId", sequence, snapshot, downloads
    }
}

// Supervisor -> DownloadState -> onboarding / Models. Connection fences every action.
final class DownloadState: ObservableObject {
    @Published private(set) var snapshot: DownloadSnapshot?
    @Published private(set) var isCurrent = false
    @Published private(set) var speechReady = false
    @Published private(set) var writingReady = false
    @Published private(set) var pending: [DownloadKind: String] = [:]
    @Published private(set) var selectionErrors: [DownloadKind: String] = [:]
    private var selectionRequests: [DownloadKind: String] = [:]
    /// Smoothed throughput per in-flight download (`ModelDownload.id`).
    private(set) var rates: [String: DownloadRateEstimator] = [:]
    /// Injected by selftests; production reads the wall clock.
    var now: () -> Date = Date.init
    private var connected = false
    private var writingLoadedStatus: Bool?
    private var send: (([String: Any]) -> Void)?

    var downloads: [ModelDownload] { snapshot?.downloads ?? [] }
    var protectedModels: Set<String> {
        Set(downloads.flatMap { [$0.model, $0.activeModel].compactMap { $0 } })
            .union(pending.values)
    }

    func bind(_ send: @escaping ([String: Any]) -> Void) { self.send = send }

    func connect() {
        connected = true
        isCurrent = false
        speechReady = false
        writingReady = false
        send?(["cmd": "download_status"])
        send?(["cmd": "status"])
    }

    func disconnect() {
        connected = false
        isCurrent = false
        speechReady = false
        writingReady = false
    }

    func invalidate() { isCurrent = false }

    @discardableResult
    func apply(_ value: DownloadSnapshot) -> Bool {
        guard connected else { return false }
        if let old = snapshot, old.engineID == value.engineID, value.sequence < old.sequence {
            return false
        }
        let previous = snapshot
        if snapshot?.engineID != value.engineID {
            speechReady = false
            writingReady = false
            writingLoadedStatus = nil
            pending = [:]
            selectionRequests = [:]
            selectionErrors = [:]
            rates = [:]
        }
        recordProgress(value.downloads)
        // Idle unload changes cleanup_loaded without changing the coordinator's adoption snapshot.
        if primaryWritingKey(snapshot) != primaryWritingKey(value) {
            writingLoadedStatus = nil
        }
        snapshot = value
        isCurrent = true
        // active_model is live adoption; an auxiliary ready item is not primary readiness.
        if value.downloads.contains(where: { $0.kind == .stt && $0.state == .ready && $0.activeModel == $0.model }) {
            speechReady = true
        }
        writingReady = writingLoadedStatus ?? (primaryWritingKey(value) != nil)
        for item in value.downloads where item.state == .ready && item.model == item.activeModel {
            // Repeated serving A cannot acknowledge a later A request; require a live adoption transition.
            let prior = previous?.downloads.first { $0.model == item.model && $0.kind == item.kind }
            guard prior?.state != .ready || prior?.activeModel != item.activeModel
                    || prior?.attempt != item.attempt else { continue }
            accept(model: item.model, kind: item.kind)
        }
        return true
    }

    private func primaryWritingKey(_ value: DownloadSnapshot?) -> String? {
        guard let item = value?.downloads.first(where: {
            $0.kind == .cleanup && $0.state == .ready && $0.activeModel == $0.model
        }) else { return nil }
        return "\(item.model):\(item.attempt)"
    }

    func readiness(speech: Bool?, writing: Bool?) {
        guard connected else { return }
        if let speech { speechReady = speech }
        if let writing {
            writingLoadedStatus = writing
            writingReady = writing
        }
    }

    /// Requests `model` and records it as pending in the same call, so every
    /// picker can move its checkmark before the engine round-trip.
    @discardableResult
    func select(model: String, kind: DownloadKind) -> Bool {
        guard connected, isCurrent, !model.isEmpty else { return false }
        let requestID = UUID().uuidString
        pending[kind] = model
        selectionRequests[kind] = requestID
        selectionErrors[kind] = nil
        if abandoned[kind] == model { abandoned[kind] = nil }
        send?(["cmd": "set_model", "model": model, "kind": kind.rawValue,
               "request_id": requestID])
        return true
    }

    /// The model a picker should check: the request in flight, else the one
    /// serving. Never waits on download or adoption.
    func displayedSelection(_ kind: DownloadKind, active: String) -> String {
        pending[kind] ?? active
    }

    /// Abandons the pending switch and keeps `active` serving. The wire has no
    /// transfer cancel, so this is an ordinary tracked request for `active`:
    /// the engine's newer generation supersedes the abandoned pick before
    /// adoption, and a refusal (busy mid-dictation) still surfaces as a
    /// selection error instead of letting the abandoned pick win silently.
    @discardableResult
    func cancelSelection(_ kind: DownloadKind, revertTo active: String) -> Bool {
        guard connected, let target = pending[kind], target != active, !active.isEmpty else {
            return false
        }
        guard select(model: active, kind: kind) else { return false }
        abandoned[kind] = target
        return true
    }

    /// The last pick the user cancelled, per kind. Its engine entry ends as a
    /// `model_selection_superseded` failure, which is the user's own choice,
    /// not an error worth showing.
    @Published private(set) var abandoned: [DownloadKind: String] = [:]

    /// A failure the Models page should surface. Hides the supersession a
    /// Cancel (or a later pick) causes on purpose.
    func isUserVisibleFailure(_ item: ModelDownload) -> Bool {
        guard item.state == .failed || item.state == .retry_wait else { return false }
        if item.error?.code == "model_selection_superseded" { return false }
        return true
    }

    // MARK: Progress and time remaining

    private func recordProgress(_ downloads: [ModelDownload]) {
        let at = now()
        var next: [String: DownloadRateEstimator] = [:]
        for item in downloads where item.state == .downloading {
            var estimator = rates[item.id] ?? DownloadRateEstimator(attempt: item.attempt)
            if estimator.attempt != item.attempt {
                estimator = DownloadRateEstimator(attempt: item.attempt)
            }
            estimator.record(bytes: item.bytesReceived, at: at)
            next[item.id] = estimator
        }
        rates = next
    }

    /// Compact progress copy for an inline row, e.g. "42% · ~12s left" and
    /// "140 / 335 MB". Nil unless `item` is transferring bytes.
    func progress(for item: ModelDownload) -> DownloadProgressText? {
        guard item.state == .downloading else { return nil }
        let rate = rates[item.id]
        return DownloadProgressText(
            received: item.bytesReceived, total: item.bytesTotal,
            bytesPerSecond: rate?.bytesPerSecond,
            hasSamples: rate?.hasEstimate ?? false)
    }

    /// Where one model row stands, from the authoritative snapshot plus the
    /// optimistic pick. `active` is the model serving `kind` now; `cached`
    /// says whether its weights are already on this Mac.
    func rowPhase(model: String, kind: DownloadKind, active: String, cached: Bool) -> ModelRowPhase {
        let item = downloads.first { $0.model == model && $0.kind == kind }
        let target = pending[kind]
        if let target, target != active {
            if model == active { return .activeUntilReady }
            if model == target {
                guard let item else { return cached ? .loading : .preparing }
                switch item.state {
                case .queued: return cached ? .loading : .preparing
                case .downloading:
                    if item.bytesReceived == 0 { return .preparing }
                    return .downloading(progress(for: item)
                        ?? DownloadProgressText(received: item.bytesReceived, total: item.bytesTotal,
                                                bytesPerSecond: nil, hasSamples: false))
                case .verifying, .loading, .ready: return .loading
                case .retry_wait: return .retrying
                case .failed: return .failed(item.error?.message ?? "Download failed")
                }
            }
        } else if model == active, !active.isEmpty {
            return .active
        }
        if let item, model != abandoned[kind] {
            switch item.state {
            case .queued: return cached ? .loading : .preparing
            case .downloading:
                if item.bytesReceived == 0 { return .preparing }
                return .downloading(progress(for: item)
                    ?? DownloadProgressText(received: item.bytesReceived, total: item.bytesTotal,
                                            bytesPerSecond: nil, hasSamples: false))
            case .verifying, .loading: return .loading
            case .retry_wait: return .retrying
            case .failed where isUserVisibleFailure(item):
                return .failed(item.error?.message ?? "Download failed")
            case .ready, .failed: break
            }
        }
        return cached ? .downloaded : .idle
    }

    func accept(model: String, kind: DownloadKind, requestID: String? = nil) {
        guard pending[kind] == model else { return }
        if let requestID, requestID != selectionRequests[kind] { return }
        pending[kind] = nil
        selectionRequests[kind] = nil
        selectionErrors[kind] = nil
    }

    // Only an identified rejection can settle a request; unscoped errors may belong to other work.
    func reject(model: String, kind: DownloadKind, requestID: String, message: String) {
        guard connected, pending[kind] == model, selectionRequests[kind] == requestID else { return }
        pending[kind] = nil
        selectionRequests[kind] = nil
        selectionErrors[kind] = message
    }

    func canAct(_ item: ModelDownload, _ action: DownloadAction) -> Bool {
        guard connected, isCurrent,
              downloads.contains(item) else { return false }
        return action == .retry ? item.retryAllowed : item.restartAllowed
    }

    func request(_ item: ModelDownload, _ action: DownloadAction) {
        guard canAct(item, action) else { return }
        // Clear any stale selection refusal for this kind before retrying so
        // the banner never mixes a prior error with the active retry transfer.
        selectionErrors[item.kind] = nil
        if abandoned[item.kind] == item.model { abandoned[item.kind] = nil }
        // The detached decision publishes after reaping; an immediate read can precede its reply.
        isCurrent = false
        send?(["cmd": action.rawValue, "model": item.model,
               "kind": item.kind.rawValue, "attempt": item.attempt])
    }
}

/// Exponentially smoothed transfer rate for one download attempt. Engine
/// snapshots arrive irregularly (byte progress is coalesced), so each sample
/// contributes in proportion to the bytes it covers, not one vote per frame.
struct DownloadRateEstimator: Equatable {
    let attempt: String
    private(set) var bytesPerSecond: Double?
    private var lastBytes: Int64?
    private var lastAt: Date?
    private var firstAt: Date?

    /// Weight of the newest interval. 0.3 settles within a few seconds yet
    /// rides out a single slow chunk without the ETA jumping.
    static let smoothing = 0.3
    /// No estimate until this much transfer time has been observed.
    static let warmup: TimeInterval = 1.0

    init(attempt: String) { self.attempt = attempt }

    mutating func record(bytes: Int64, at: Date) {
        defer { lastBytes = bytes; lastAt = at }
        guard let lastBytes, let lastAt else {
            firstAt = at
            return
        }
        // A file restart rewinds the counter; start the clock again.
        guard bytes >= lastBytes else {
            firstAt = at
            bytesPerSecond = nil
            return
        }
        let interval = at.timeIntervalSince(lastAt)
        guard interval > 0.05, bytes > lastBytes else { return }
        let sample = Double(bytes - lastBytes) / interval
        bytesPerSecond = bytesPerSecond.map {
            $0 + Self.smoothing * (sample - $0)
        } ?? sample
    }

    /// True once enough wall time has passed for the rate to mean something.
    var hasEstimate: Bool {
        guard let bytesPerSecond, bytesPerSecond > 0, let firstAt, let lastAt else { return false }
        return lastAt.timeIntervalSince(firstAt) >= Self.warmup
    }
}

/// Human copy for one transfer: "42% · ~12s left" and "140 / 335 MB".
struct DownloadProgressText: Equatable {
    let received: Int64
    let total: Int64?
    let bytesPerSecond: Double?
    let hasSamples: Bool

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }

    /// Whole percent, floored so a transfer never reads 100% before it ends.
    var percent: Int? { fraction.map { Int(($0 * 100).rounded(.down)) } }

    /// Seconds left at the smoothed rate, nil until it is trustworthy.
    var secondsRemaining: Double? {
        guard hasSamples, let total, let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        return max(0, Double(total - received) / bytesPerSecond)
    }

    /// "~12s left", "~2m left", "~1h 5m left", or "Calculating time…".
    var timeRemaining: String {
        guard let seconds = secondsRemaining else {
            return L10n.text("Calculating time…")
        }
        return Self.timeRemaining(seconds)
    }

    static func timeRemaining(_ seconds: Double) -> String {
        if seconds < 1.5 { return L10n.text("Almost done") }
        if seconds < 60 {
            return L10n.format("~%@s left", String(Int(seconds.rounded())))
        }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return L10n.format("~%@m left", String(minutes)) }
        return L10n.format("~%@h %@m left", String(minutes / 60), String(minutes % 60))
    }

    /// "140 / 335 MB" (or "0.4 / 1.6 GB"); "140 MB" while the total is unknown.
    var bytes: String {
        guard let total, total > 0 else {
            let (value, unit) = Self.scaled(received, unitOf: received)
            return "\(value) \(unit)"
        }
        let (value, unit) = Self.scaled(received, unitOf: total)
        let (totalValue, _) = Self.scaled(total, unitOf: total)
        return "\(value) / \(totalValue) \(unit)"
    }

    /// "42% · ~12s left"; "140 MB · Calculating time…" without a total.
    var summary: String {
        if let percent { return "\(percent)% · \(timeRemaining)" }
        return "\(bytes) · \(timeRemaining)"
    }

    /// Decimal units, matching the catalog's advertised sizes.
    private static func scaled(_ bytes: Int64, unitOf reference: Int64) -> (String, String) {
        if reference >= 1_000_000_000 {
            return (String(format: "%.1f", Double(bytes) / 1_000_000_000), "GB")
        }
        return (String(Int((Double(bytes) / 1_000_000).rounded())), "MB")
    }
}

/// Where a model row stands on the Models page. Order of precedence lives in
/// `DownloadState.rowPhase`.
enum ModelRowPhase: Equatable {
    /// Serving, nothing else requested for its kind.
    case active
    /// Still serving while another pick of the same kind gets ready.
    case activeUntilReady
    /// Picked; no bytes yet.
    case preparing
    /// Picked; bytes arriving.
    case downloading(DownloadProgressText)
    /// Picked; verifying files or loading into memory.
    case loading
    /// Picked; the engine waits before retrying a transfer.
    case retrying
    case failed(String)
    /// Not picked, but its weights are already on this Mac.
    case downloaded
    case idle

    /// The row shows a checkmark: it is (or is about to be) the choice.
    var isChosen: Bool {
        switch self {
        case .active, .preparing, .downloading, .loading, .retrying: return true
        default: return false
        }
    }

    /// A pick still in flight, which a Cancel can abandon.
    var isInFlight: Bool {
        switch self {
        case .preparing, .downloading, .loading, .retrying: return true
        default: return false
        }
    }
}

// Per-phase deadlines are measured from receipt, not edit submission.
enum EditPhase: String { case loading, inference }
struct EditDeadline {
    private(set) var id: String?
    private(set) var deadline: Date?
    private(set) var phase: EditPhase?

    mutating func start(id: String, now: Date, budget: TimeInterval) {
        self.id = id
        deadline = now.addingTimeInterval(budget)
        phase = nil
    }

    mutating func receive(id: String?, phase: EditPhase, budget: TimeInterval, now: Date) -> Bool {
        guard let id, id == self.id, budget.isFinite, budget > 0 else { return false }
        self.phase = phase
        deadline = now.addingTimeInterval(budget)
        return true
    }

    mutating func clear() { self = EditDeadline() }
}
