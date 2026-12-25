import AppKit
import ApplicationServices
import Foundation

enum ActionProgress: Equatable {
    case readingScreen
    case planning(turn: Int)
    case executing(step: Int, total: Int, description: String)
    case retrying(String)
    /// Waiting for the user: Return runs it, Esc cancels.
    case confirming(ActionHold)

    var hudMessage: String {
        switch self {
        case .readingScreen:
            return "Reading screen · Esc cancels"
        case .planning(let turn):
            return (turn > 1 ? "Looking again" : "Planning") + " · Esc cancels"
        case .executing(let step, let total, let description):
            let short = String(description.prefix(42))
            return "\(step)/\(total) \(short) · Esc cancels"
        case .retrying:
            return "Trying another way · Esc cancels"
        case .confirming(let hold):
            return hold.title
        }
    }
}

/// What the planner is told about the Mac before it reads the screen: running
/// apps, the selection, what just happened, and which brain to use. Needs no
/// permission beyond the Accessibility grant Velora already holds.
struct ActionContextSnapshot {
    var frontmostBundle: String = ""
    var runningApps: [String] = []
    var selection: String = ""
    var defaultBrowser: String = ""
    var systemProfile: String = ""
    var shellAccessEnabled: Bool = false
    var brain = ActionBrain()
    var recentHistory: [String] = []

    var payload: [String: Any] {
        [
            "running_apps": runningApps,
            "selection": selection,
            "default_browser": defaultBrowser,
            "system_profile": systemProfile,
            "shell_access_enabled": shellAccessEnabled,
            "brain_backend": brain.backend.rawValue,
            "ollama_host": brain.ollamaHost,
            "ollama_model": brain.ollamaModel,
            "recent_history": recentHistory,
        ]
    }

    /// `frontmost` is passed in because by the time this runs Velora's own HUD
    /// may be key.
    static func capture(
        frontmost: NSRunningApplication?,
        selection: String = "",
        shellAccessEnabled: Bool = false,
        brain: ActionBrain = ActionBrain()
    ) -> ActionContextSnapshot {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let profile = SystemProfile.current()
        return ActionContextSnapshot(
            frontmostBundle: frontmost?.bundleIdentifier ?? "",
            runningApps: NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }
                .compactMap(\.localizedName).filter { !$0.isEmpty },
            // Bounded: a whole selected document would push the command itself
            // out of a small model's view.
            selection: String(selection.prefix(2_000)),
            defaultBrowser: profile.defaultBrowser.isEmpty
                ? NativeSystemHands.defaultBrowserName : profile.defaultBrowser,
            systemProfile: String(profile.promptSummary.prefix(240)),
            shellAccessEnabled: shellAccessEnabled,
            brain: brain,
            recentHistory: ActionRecentMemory.shared.recent())
    }
}

/// Which model plans actions, and where it runs.
struct ActionBrain: Equatable {
    enum Backend: String, CaseIterable {
        case local, ollama, claude, codex, pi

        var title: String {
            switch self {
            case .local: return L10n.text("On this Mac")
            case .ollama: return "Ollama / DeepSeek"
            case .claude: return "Claude"
            case .codex: return "Codex"
            case .pi: return "Pi"
            }
        }
    }

    static let defaultOllamaHost = "http://127.0.0.1:11434"
    static let defaultOllamaModel = "deepseek-v4.1-flash:1214-cloud"

    var backend: Backend = .local
    var ollamaHost = defaultOllamaHost
    var ollamaModel = defaultOllamaModel

    /// Whether planning sends screen text off this Mac. Ollama is remote when
    /// the model is a cloud one or the server is another machine.
    var isRemote: Bool {
        switch backend {
        case .local: return false
        case .claude, .codex, .pi: return true
        case .ollama:
            let host = URL(string: ollamaHost)?.host()?.lowercased() ?? ""
            return ollamaModel.hasSuffix("cloud")
                || !(["127.0.0.1", "localhost", "::1"].contains(host))
        }
    }

    /// `http(s)://host[:port]` and nothing else: no path, no password in it.
    /// Nil when `text` is not one.
    static func cleanHost(_ text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !text.contains("://") { text = "http://" + text }
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.query == nil,
              ["", "/"].contains(parts.path) else { return nil }
        return "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
    }

    /// "deepseek-v4.1-flash:1214-cloud". Nil when `text` is not a model name.
    static func cleanModel(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:"))
        guard !text.isEmpty, text.count <= 120,
              text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return text
    }
}

/// What one finished action leaves behind for the next: enough for "now send
/// that to Priya" to know what "that" is.
struct ActionMemory: Equatable {
    var command: String
    var app = ""
    var window = ""
    var url = ""
    /// The last thing typed or copied.
    var text = ""
    /// The last thing read or answered.
    var answer = ""

    /// “reply that I'm late” in Slack (#general) · text: “I'm late”
    var line: String {
        var out = "“\(ActionStep.clip(command, 120))”"
        if !app.isEmpty { out += " in \(app)" }
        if !window.isEmpty { out += " (\(ActionStep.clip(window, 60)))" }
        if !url.isEmpty { out += " at \(ActionStep.clip(url, 100))" }
        if !text.isEmpty { out += " · text: “\(ActionStep.clip(text, 200))”" }
        if !answer.isEmpty { out += " · result: “\(ActionStep.clip(answer, 160))”" }
        return String(out.prefix(700))
    }
}

/// The last few finished actions, for follow-ups. In memory only, and gone
/// after five minutes.
final class ActionRecentMemory {
    static let shared = ActionRecentMemory()

    static let maxEntries = 3
    static let ttlSeconds: TimeInterval = 300

    private let lock = NSLock()
    private var entries: [(at: TimeInterval, memory: ActionMemory)] = []

    func record(_ memory: ActionMemory, now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }
        entries.append((now, memory))
        entries = entries.filter { now - $0.at <= Self.ttlSeconds }.suffix(Self.maxEntries)
    }

    func recent(now: TimeInterval = Date().timeIntervalSince1970) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { now - $0.at <= Self.ttlSeconds }.map(\.memory.line)
    }

    func clear() {
        lock.lock()
        entries = []
        lock.unlock()
    }
}

/// The window an action finished in.
struct ActionCompletionTarget: Equatable {
    let appName: String
    let bundleID: String
    let pid: Int?
    let windowID: Int?
    let processIdentity: CuaProcessIdentity?

    init(
        appName: String, bundleID: String,
        pid: Int? = nil, windowID: Int? = nil,
        processIdentity: CuaProcessIdentity? = nil
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowID = windowID
        self.processIdentity = pid.flatMap { value in
            processIdentity?.pid == pid_t(value) ? processIdentity : nil
        }
    }
}

/// Outcome of one spoken command, for the HUD and the log.
enum ActionResult {
    /// Planned only; nothing was executed (a dry run).
    case planned([ActionStep])
    /// The next step would send something and the caller had not agreed to
    /// that. It did not run.
    case needsApproval(ActionHold)
    /// Every step ran and none of the local checks found a problem.
    case completed(goal: String, trace: [String], target: ActionCompletionTarget? = nil)
    /// Every step ran, but the last one changed nothing on screen.
    case performedUnverified(goal: String, trace: [String], target: ActionCompletionTarget? = nil)
    case failed(reason: String, trace: [String])
    case cancelled
}

struct ActionVoiceCompletionNotice: Equatable {
    let verified: Bool
    let symbol: String
    let message: String
    let target: ActionCompletionTarget?
}

extension ActionResult {
    /// Successful transport payload for CLI callers.
    func controlSuccessPayload(execute: Bool) -> [String: Any]? {
        switch self {
        case .completed(let goal, let trace, _):
            return ["ok": true, "executed": execute, "completed": true, "verified": true,
                    "goal": goal, "trace": trace]
        case .performedUnverified(let goal, let trace, _):
            return ["ok": true, "executed": true, "completed": false, "verified": false,
                    "goal": goal, "trace": trace]
        default:
            return nil
        }
    }

    var voiceCompletionNotice: ActionVoiceCompletionNotice? {
        switch self {
        case .completed(let goal, _, let target):
            return ActionVoiceCompletionNotice(
                verified: true, symbol: "checkmark.circle.fill",
                message: goal.isEmpty ? "Done" : "Done · \(String(goal.prefix(160)))",
                target: target)
        case .performedUnverified(_, _, let target):
            return ActionVoiceCompletionNotice(
                verified: false, symbol: "circle.dashed",
                message: "Ran, but nothing changed on screen", target: target)
        default:
            return nil
        }
    }
}

/// Bridges the engine's events to the loop's background queue, for exactly one
/// action.
final class EngineTurnPlanner: ActionTurnPlanner {
    /// Longest silence between two events of one turn.
    static let silenceSeconds: TimeInterval = 75

    let id = UUID().uuidString
    private let send: ([String: Any]) -> Void
    private let condition = NSCondition()
    private var events: [ActionPlannerEvent] = []
    /// The engine numbers turns the same way. An event from an earlier one is
    /// about a screen that is gone.
    private var turn = 0
    private var cancelled = false

    init(send: @escaping ([String: Any]) -> Void) {
        self.send = send
    }

    /// Called on the main queue with every engine event; keeps this action's.
    func handle(_ event: EngineEvent) {
        switch event {
        case .actionStep(let id, let turn, let step) where id == self.id:
            push(.step(step), turn: turn)
        case .actionTurn(let id, let report) where id == self.id:
            push(.end(done: report.done, summary: report.summary), turn: report.turn)
        case .actionFailed(let id, let turn, let error, let code) where id == self.id:
            push(.failure(reason: error, code: code), turn: turn)
        default:
            break
        }
    }

    private func push(_ event: ActionPlannerEvent, turn: Int?) {
        condition.lock()
        defer { condition.unlock() }
        if let turn, turn != self.turn { return }
        events.append(event)
        condition.signal()
    }

    private func open(_ json: [String: Any]) {
        condition.lock()
        let stopped = cancelled
        if !stopped {
            turn += 1
            events = []
        }
        condition.unlock()
        if stopped { return }  // Esc came first; its event is still waiting
        // One app returning NaN geometry must not make JSONSerialization drop
        // the message and leave the loop waiting for an answer to it.
        guard JSONSerialization.isValidJSONObject(json) else {
            push(.failure(reason: "the screen could not be read", code: "invalid_observation"), turn: nil)
            return
        }
        send(json)
    }

    func start(transcript: String, context: [String: Any]) {
        open(["cmd": "action_start", "id": id, "transcript": transcript, "context": context])
    }

    func observe(_ observation: [String: Any]) {
        open(["cmd": "action_observe", "id": id, "observation": observation])
    }

    func next() -> ActionPlannerEvent {
        let deadline = Date().addingTimeInterval(Self.silenceSeconds)
        condition.lock()
        defer { condition.unlock() }
        while events.isEmpty {
            guard condition.wait(until: deadline) else {
                return .failure(reason: "planning timed out", code: "timeout")
            }
        }
        return events.removeFirst()
    }

    var waiting: Int {
        condition.lock()
        defer { condition.unlock() }
        return events.reduce(0) { count, event in
            if case .step = event { return count + 1 }
            return count
        }
    }

    /// Esc: wake the loop at once, whatever the engine is doing.
    func cancel() {
        condition.lock()
        cancelled = true
        events = [.failure(reason: "the action was cancelled", code: "cancelled")]
        condition.signal()
        condition.unlock()
        send(["cmd": "action_cancel", "id": id])
    }

    func end() {
        send(["cmd": "action_end", "id": id])
    }
}

/// Owns one action from transcript to outcome and reports it on the main
/// queue.
final class ActionCoordinator {
    private let client: EngineClient
    private let host: ActionHost
    private var runner: ActionLoopRunner?
    private var planner: EngineTurnPlanner?
    private var completion: ((ActionResult) -> Void)?
    private(set) var isExecuting = false
    /// The question on screen, while there is one.
    private(set) var pendingHold: ActionHold?

    init(client: EngineClient, host: ActionHost) {
        self.client = client
        self.host = host
    }

    var isRunning: Bool { runner != nil }
    var activeActionID: String? { planner?.id }

    /// Runs one command. `completion` fires once, on the main queue. With
    /// `execute: false` the plan comes back and nothing happens to the Mac.
    func perform(
        transcript: String,
        context: ActionContextSnapshot,
        execute: Bool,
        sends: ActionSendPolicy,
        progress: ((ActionProgress) -> Void)?,
        completion: @escaping (ActionResult) -> Void
    ) {
        guard !isRunning else {
            completion(.failed(reason: "another action is already running", trace: []))
            return
        }
        let client = client
        let planner = EngineTurnPlanner(send: { json in
            DispatchQueue.main.async { client.send(json: json) }
        })
        let runner = ActionLoopRunner(
            host: host, planner: planner, execute: execute, sends: sends,
            installedApps: InstalledApps.shared.entries().map(\.name)
        ) { [weak self] value in
            DispatchQueue.main.async {
                guard let self, self.planner === planner else { return }
                if case .confirming(let hold) = value { self.pendingHold = hold } else { self.pendingHold = nil }
                if case .executing = value { self.isExecuting = true }
                progress?(value)
            }
        }
        self.planner = planner
        self.runner = runner
        self.completion = completion
        isExecuting = false
        let said = transcript.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if said.hasPrefix("new task") || said.hasPrefix("forget") {
            ActionRecentMemory.shared.clear()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (result, memory) = runner.run(transcript: transcript, context: context)
            if let memory { ActionRecentMemory.shared.record(memory) }
            DispatchQueue.main.async { self?.finish(result) }
        }
    }

    func cancel() {
        runner?.cancel()
        planner?.cancel()
    }

    /// Return or Esc on the question. False when nothing was being asked.
    @discardableResult
    func answerHold(_ yes: Bool) -> Bool {
        guard pendingHold != nil else { return false }
        pendingHold = nil
        runner?.answer(yes)
        return true
    }

    /// Feed engine events here. Ignores anything that isn't this action's.
    func handle(_ event: EngineEvent) {
        guard let planner else { return }
        if case .actionTurn(let id, let report) = event, id == planner.id {
            veloraLog("Velora: action turn \(report.turn) · \(report.brain) · first step "
                      + "\(report.firstStepMs.map { "\($0)ms" } ?? "none") · \(report.ms)ms"
                      + (report.notice.isEmpty ? "" : " · \(report.notice)"))
        }
        planner.handle(event)
    }

    private func finish(_ result: ActionResult) {
        switch result {
        case .completed(_, let trace, _), .performedUnverified(_, let trace, _), .failed(_, let trace):
            for line in trace { veloraLog("Velora: action · \(line)") }
        case .planned, .needsApproval, .cancelled:
            break
        }
        switch result {
        case .completed: veloraLog("Velora: action completed")
        case .performedUnverified: veloraLog("Velora: action ran; the last step changed nothing on screen")
        case .failed(let reason, _): veloraLog("Velora: action failed: \(reason)")
        case .needsApproval(let hold): veloraLog("Velora: action needs approval: \(hold.kind.rawValue)")
        case .cancelled: veloraLog("Velora: action cancelled")
        case .planned: break
        }
        runner = nil
        planner = nil
        isExecuting = false
        pendingHold = nil
        // Nilled first, so a callback that starts another action cannot be
        // mistaken for a second completion of this one.
        let callback = completion
        completion = nil
        callback?(result)
    }
}
