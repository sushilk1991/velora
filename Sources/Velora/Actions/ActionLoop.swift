import Foundation

/// One thing the planner said.
enum ActionPlannerEvent {
    /// A step, the moment the model finished writing it. Raw JSON:
    /// `ActionStep.decode` decides what it means.
    case step(Any)
    /// The plan for this screen is complete. `done` means the task is, too.
    case end(done: Bool, summary: String)
    case failure(reason: String, code: String)
}

/// How one planning turn went.
struct ActionTurnReport: Equatable {
    var turn: Int
    var done: Bool
    var summary = ""
    var stepCount = 0
    var ms = 0
    /// From asking to the first step that could run.
    var firstStepMs: Int?
    /// Which model wrote it: "ollama:deepseek-v4.1-flash:1214-cloud".
    var brain = ""
    /// Set when it was not the model that was asked for.
    var notice = ""
}

/// The engine's side of one action. `start` and `observe` open a turn; `next`
/// blocks until that turn says something. Opening a turn drops whatever the
/// one before it had left to say.
protocol ActionTurnPlanner: AnyObject {
    func start(transcript: String, context: [String: Any])
    func observe(_ observation: [String: Any])
    func next() -> ActionPlannerEvent
    /// Steps already written but not yet taken.
    var waiting: Int { get }
    func end()
}

/// Whether an action may send things.
enum ActionSendPolicy: Equatable {
    /// Ask on screen: Return sends, Esc cancels.
    case ask
    /// The caller already said yes (`velora act --allow-send`).
    case approve
    /// The caller did not: stop and say so.
    case refuse
}

/// Drives one action: the planner writes steps, each runs as soon as it is
/// written, and the planner looks at the screen again only when it has to.
///
///     plan ──► step ──► step ──► step ──► done
///                         │
///                         └─ missed: look again, plan the rest
///
/// A task that goes as planned costs one model call. No model is asked whether
/// a step is safe or whether it worked: `ActionSafetyGate` and
/// `ActionExecutor` answer both from the screen.
final class ActionLoopRunner {
    /// Mirrors `MAX_TURNS` in the engine.
    static let maxTurns = 14
    static let wallClockSeconds: TimeInterval = 180
    static let approvalSeconds: TimeInterval = 30
    /// The same step failing the same way this often is not going to work.
    static let repeatedMisses = 3
    private static let keptOutputs = 4
    private static let outputCharacters = 24_000

    private let host: ActionHost
    private let planner: ActionTurnPlanner
    private let execute: Bool
    private let sends: ActionSendPolicy
    private let installedApps: [String]
    private let approvalTimeout: TimeInterval
    private let progress: (ActionProgress) -> Void

    private let lock = NSLock()
    private var cancelled = false
    private var question: DispatchSemaphore?
    private var approved = false

    private var trace: [String] = []
    private var ran: [String] = []
    private var outputs: [(step: String, text: String)] = []
    private var misses: [String: Int] = [:]
    private var stepsRun = 0
    private var waited: TimeInterval = 0
    private var refusedSend: ActionHold?

    init(host: ActionHost, planner: ActionTurnPlanner, execute: Bool = true,
         sends: ActionSendPolicy = .ask, installedApps: [String] = [],
         approvalTimeout: TimeInterval = ActionLoopRunner.approvalSeconds,
         progress: @escaping (ActionProgress) -> Void = { _ in }) {
        self.host = host
        self.planner = planner
        self.execute = execute
        self.sends = sends
        self.installedApps = installedApps
        self.approvalTimeout = approvalTimeout
        self.progress = progress
    }

    // MARK: From the main thread

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        answer(false)
    }

    /// The user's answer to the question on screen, if one is up.
    func answer(_ yes: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let question else { return }
        approved = yes && !cancelled
        self.question = nil
        question.signal()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    // MARK: The loop

    private enum TurnEnd {
        case done(String)
        case more
        case missed(String)
        case finished(ActionResult)
    }

    func run(transcript: String, context: ActionContextSnapshot) -> (result: ActionResult, memory: ActionMemory?) {
        host.beginActionInputSession(command: transcript)
        defer {
            planner.end()
            host.endActionInputSession()
        }
        let executor = ActionExecutor(
            host: host, command: transcript,
            approve: { [unowned self] in self.approve($0) },
            isCancelled: { [unowned self] in self.isCancelled })
        let result = work(transcript, context, executor)
        var memory: ActionMemory?
        switch result {
        case .completed, .performedUnverified:
            memory = ActionMemory(
                command: transcript, app: executor.front?.name ?? "",
                window: executor.refs.snapshot?.windowTitle ?? "",
                url: host.frontmostPageURL() ?? "",
                text: executor.lastText, answer: executor.lastAnswer ?? outputs.last?.text ?? "")
        default: break
        }
        return (result, memory)
    }

    private func work(_ transcript: String, _ context: ActionContextSnapshot,
                      _ executor: ActionExecutor) -> ActionResult {
        if let quick = ActionIntents.steps(for: transcript, installedApps: installedApps) {
            if !execute { return .planned(quick) }
            var worked = true
            for step in quick where worked {
                switch take(step, executor) {
                case nil: break
                case .finished(let result): return result
                default: worked = false
                }
            }
            if worked { return complete(transcript, executor) }
            ran = []
        }

        let started = host.now()
        progress(.readingScreen)
        var payload = context.payload
        payload["screen"] = executor.observe()
        executor.note(payload["selection"] as? String)
        executor.note((payload["recent_history"] as? [String])?.joined(separator: "\n"))
        if isCancelled { return .cancelled }
        progress(.planning(turn: 1))
        planner.start(transcript: transcript, context: payload)

        var emptyTurns = 0
        for turn in 1...Self.maxTurns {
            let before = stepsRun
            var failed: String?
            switch playTurn(executor) {
            case .finished(let result):
                return result
            case .done(let summary):
                guard stepsRun > 0 else {
                    return .failed(reason: summary.isEmpty ? "there was nothing to do" : summary, trace: trace)
                }
                return complete(summary.isEmpty ? transcript : summary, executor)
            case .more:
                emptyTurns = stepsRun == before ? emptyTurns + 1 : 0
                if emptyTurns >= 2 { return .failed(reason: "the planner ran out of ideas", trace: trace) }
            case .missed(let reason):
                failed = reason
                progress(.retrying(reason))
            }
            guard turn < Self.maxTurns else { break }
            guard host.now() - started - waited < Self.wallClockSeconds else {
                return .failed(reason: "it took too long", trace: trace)
            }
            var observation: [String: Any] = [
                "ran": ran,
                "outputs": outputs.map { ["step": $0.step, "text": $0.text] },
                "screen": executor.observe(),
            ]
            if let failed { observation["failed"] = failed }
            ran = []
            outputs = []
            if isCancelled { return .cancelled }
            planner.observe(observation)
            progress(.planning(turn: turn + 1))
        }
        return .failed(reason: "it needed too many steps", trace: trace)
    }

    /// Runs steps as they arrive until the turn ends or one of them misses.
    private func playTurn(_ executor: ActionExecutor) -> TurnEnd {
        var plan: [ActionStep] = []
        while true {
            switch planner.next() {
            case .step(let raw):
                if isCancelled { return .finished(.cancelled) }
                let step: ActionStep
                do { step = try ActionStep.decode(raw) } catch {
                    let message = (error as? ActionStepError)?.message ?? "a step could not be read"
                    return execute ? missed("a step", message)
                        : .finished(.failed(reason: message, trace: trace))
                }
                if !execute {
                    plan.append(step)
                    continue
                }
                if let end = take(step, executor) { return end }
            case .end(let done, let summary):
                if !execute { return .finished(.planned(plan)) }
                return done ? .done(summary) : .more
            case .failure(let reason, let code):
                if isCancelled || code == "cancelled" { return .finished(.cancelled) }
                // The model wrote nothing usable; showing it the screen again
                // is worth one more try.
                if code == "plan_invalid", execute { return missed("the plan", reason) }
                return .finished(.failed(reason: reason, trace: trace))
            }
        }
    }

    /// One step. Nil when it worked and the plan goes on.
    private func take(_ step: ActionStep, _ executor: ActionExecutor) -> TurnEnd? {
        progress(.executing(step: stepsRun + 1, total: stepsRun + 1 + planner.waiting,
                            description: step.title))
        let started = host.now()
        let outcome = executor.run(step)
        let ms = Int((host.now() - started) * 1_000)
        switch outcome {
        case .done(let output):
            stepsRun += 1
            trace.append("\(step.receipt) · \(ms) ms")
            ran.append(step.plannerLine + (executor.unconfirmed.map { " (\($0))" } ?? ""))
            if let output {
                outputs.append((step.plannerLine, String(output.prefix(Self.outputCharacters))))
                outputs = outputs.suffix(Self.keptOutputs)
            }
            return isCancelled ? .finished(.cancelled) : nil
        case .missed(let reason):
            trace.append("\(step.receipt) · missed: \(reason)")
            return missed(step.plannerLine, reason)
        case .stopped(let reason):
            trace.append("\(step.receipt) · stopped: \(reason)")
            return .finished(.failed(reason: reason, trace: trace))
        case .declined:
            trace.append("\(step.receipt) · not approved")
            return .finished(refusedSend.map { .needsApproval($0) } ?? .cancelled)
        case .cancelled:
            return .finished(.cancelled)
        }
    }

    private func missed(_ what: String, _ reason: String) -> TurnEnd {
        let line = "\(what): \(reason)"
        misses[line, default: 0] += 1
        return misses[line]! >= Self.repeatedMisses
            ? .finished(.failed(reason: reason, trace: trace)) : .missed(line)
    }

    private func complete(_ summary: String, _ executor: ActionExecutor) -> ActionResult {
        let goal = executor.lastAnswer ?? summary
        let window = executor.window
        let target = executor.front.map {
            ActionCompletionTarget(
                appName: $0.name, bundleID: $0.bundleID, pid: window?.pid,
                windowID: window?.windowID, processIdentity: window?.processIdentity)
        }
        // The last press did nothing anyone can see. Say so instead of "Done".
        if let doubt = executor.doubt() {
            trace.append(doubt)
            return .performedUnverified(goal: goal, trace: trace, target: target)
        }
        return .completed(goal: goal, trace: trace, target: target)
    }

    // MARK: Asking

    private func approve(_ hold: ActionHold) -> Bool {
        if hold.kind == .send {
            switch sends {
            case .approve: return true
            case .refuse:
                refusedSend = hold
                return false
            case .ask: break
            }
        }
        let wait = DispatchSemaphore(value: 0)
        lock.lock()
        approved = false
        question = cancelled ? nil : wait
        let ask = !cancelled
        lock.unlock()
        guard ask else { return false }

        let asked = host.now()
        progress(.confirming(hold))
        _ = wait.wait(timeout: .now() + approvalTimeout)
        waited += host.now() - asked
        lock.lock()
        defer { lock.unlock() }
        question = nil
        return approved
    }
}
