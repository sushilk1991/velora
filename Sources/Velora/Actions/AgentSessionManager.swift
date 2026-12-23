import Foundation

/// The already-audited action kernel as seen by the new agent lifecycle.
/// Keeping this protocol narrow makes the ownership boundary explicit: the
/// agent may schedule a task, observe events, or cancel; it never receives an
/// `ActionHost` and therefore cannot bypass Swift validation or execution.
protocol AgentActionCoordinating: AnyObject {
    var isRunning: Bool { get }
    var isExecuting: Bool { get }
    var activeActionID: String? { get }
    func perform(
        transcript: String,
        context: ActionContextSnapshot,
        execute: Bool,
        sends: ActionSendPolicy,
        progress: ((ActionProgress) -> Void)?,
        completion: @escaping (ActionResult) -> Void
    )
    func cancel()
    var pendingHold: ActionHold? { get }
    @discardableResult func answerHold(_ yes: Bool) -> Bool
    func handle(_ event: EngineEvent)
}

extension ActionCoordinator: AgentActionCoordinating {}

/// Separate logical lifecycle for Agent Mode.
///
/// This owns task identity, durable receipts, cancellation and future planner
/// selection. `ActionCoordinator` remains the sole bridge into the privileged
/// ActionLoop/ActionExecutor kernel. Version one intentionally reuses the
/// already-loaded cleanup model so enabling Agent Mode adds no resident model.
final class AgentSessionManager {
    private let core: AgentActionCoordinating
    private let store: AgentTaskStore
    private var activeTaskID: String?
    private var startedAt: TimeInterval?

    convenience init(
        client: EngineClient,
        host: ActionHost,
        store: AgentTaskStore = .shared
    ) {
        self.init(core: ActionCoordinator(client: client, host: host), store: store)
    }

    init(core: AgentActionCoordinating, store: AgentTaskStore) {
        self.core = core
        self.store = store
    }

    /// Includes the short receipt-commit tail after the executor has stopped.
    /// A successor cannot start until the prior task is durably finalized.
    var isRunning: Bool { core.isRunning || activeTaskID != nil }
    var isExecuting: Bool { core.isExecuting }

    func perform(
        transcript: String,
        context: ActionContextSnapshot,
        execute: Bool = true,
        sends: ActionSendPolicy = .ask,
        progress: ((ActionProgress) -> Void)? = nil,
        completion: @escaping (ActionResult) -> Void
    ) {
        guard !core.isRunning, activeTaskID == nil else {
            completion(.failed(reason: "another action is already running", trace: []))
            return
        }

        let started = store.begin(
            command: transcript,
            context: context,
            execute: execute,
            allowSend: sends != .refuse)
        guard case .success(let taskID) = started else {
            completion(.failed(
                reason: "the private local agent ledger is unavailable",
                trace: []))
            return
        }
        activeTaskID = taskID
        startedAt = ProcessInfo.processInfo.systemUptime

        core.perform(
            transcript: transcript,
            context: context,
            execute: execute,
            sends: sends,
            progress: progress
        ) { [weak self] result in
            guard let self else {
                completion(result)
                return
            }
            let elapsed = max(
                0,
                Int(((ProcessInfo.processInfo.systemUptime - (self.startedAt ?? 0))
                     * 1_000).rounded()))
            guard let active = self.activeTaskID else {
                completion(result)
                return
            }
            self.store.finish(
                taskID: active,
                result: result,
                durationMs: elapsed
            ) { [weak self] committed in
                let delivered = committed
                    ? result
                    : Self.receiptFailure(after: result)
                guard let self else {
                    completion(delivered)
                    return
                }
                guard self.activeTaskID == active else { return }
                self.activeTaskID = nil
                self.startedAt = nil
                completion(delivered)
            }
        }
    }

    func cancel() {
        if let activeTaskID { store.recordCancelRequested(taskID: activeTaskID) }
        core.cancel()
    }

    /// The question on screen, while an action waits for one.
    var pendingHold: ActionHold? { core.pendingHold }
    @discardableResult
    func answerHold(_ yes: Bool) -> Bool { core.answerHold(yes) }

    func handle(_ event: EngineEvent) {
        if let activeTaskID, case .actionTurn(let id, let report) = event,
           id == core.activeActionID {
            store.recordTurn(taskID: activeTaskID, report: report)
        }
        core.handle(event)
    }

    private static func receiptFailure(after result: ActionResult) -> ActionResult {
        let trace: [String]
        switch result {
        case .planned(let steps): trace = steps.map(\.receipt)
        case .completed(_, let lines, _), .performedUnverified(_, let lines, _),
             .failed(_, let lines):
            trace = lines
        case .needsApproval, .cancelled: trace = []
        }
        return .failed(
            reason: "the action ended, but Velora could not save its local receipt",
            trace: trace)
    }
}
