import Foundation

/// One finished action as Settings shows it, read from the ledger.
struct ActionTrace: Identifiable, Equatable {
    let id: String
    let command: String
    let status: AgentTaskStatus
    let reason: String
    let steps: [String]
    let totalMs: Int
    /// "2 plans by ollama:deepseek-v4.1-flash, first step after 1.4 s".
    let planning: String
}

extension ActionTrace {
    init(record: AgentTaskRecord, events: [AgentTaskEventRecord]) {
        func payload(_ event: AgentTaskEventRecord) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(event.payload.utf8))) as? [String: Any] ?? [:]
        }
        id = record.id
        command = record.command
        status = record.status
        reason = record.lastError
        steps = events.filter { $0.kind == "receipt" }.compactMap { payload($0)["line"] as? String }
        totalMs = events.last { $0.kind == "finished" }?.durationMs ?? 0
        let turns = events.filter { $0.kind == "planner_turn" }
        guard let first = turns.first else {
            planning = L10n.text("Ran without a model")
            return
        }
        let brain = payload(first)["brain"] as? String ?? ""
        let firstStep = payload(first)["first_step_ms"] as? Int ?? 0
        planning = L10n.format(
            turns.count == 1 ? "%@ plan by %@, first step after %@" : "%@ plans by %@, first step after %@",
            String(turns.count), brain, Self.seconds(firstStep))
    }

    var failed: Bool { [.failed, .interrupted, .unverified].contains(status) }

    var symbol: String {
        switch status {
        case .completed, .ready, .planned: return "checkmark"
        case .cancelled: return "xmark"
        case .running: return "ellipsis"
        case .needsApproval: return "hand.raised"
        case .failed, .interrupted, .unverified: return "exclamationmark.triangle"
        }
    }

    var outcome: String {
        switch status {
        case .completed, .ready: return L10n.text("Done")
        case .planned: return L10n.text("Planned only")
        case .cancelled: return L10n.text("Cancelled")
        case .running: return L10n.text("Running")
        case .needsApproval: return L10n.text("Stopped before sending")
        case .unverified: return L10n.text("Done, but the result could not be checked")
        case .interrupted: return L10n.text("Velora quit before it finished")
        case .failed: return reason.isEmpty ? L10n.text("Failed") : reason
        }
    }

    var timing: String { totalMs > 0 ? Self.seconds(totalMs) : "" }

    private static func seconds(_ ms: Int) -> String { String(format: "%.1f s", Double(ms) / 1000) }

    static func recent(in store: AgentTaskStore, limit: Int = 10) -> [ActionTrace] {
        store.recent(limit: limit).map { ActionTrace(record: $0, events: store.events(taskID: $0.id)) }
    }
}
