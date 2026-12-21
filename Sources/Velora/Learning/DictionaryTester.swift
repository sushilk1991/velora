import Foundation

/// The Dictionary pane's "Test Dictionary": what the engine's Dictionary does
/// to a sentence, optionally as one mode, asked again as the text changes.
/// The engine answers `test_dictionary` without a model, so it is instant;
/// until it is ready the tester says so quietly instead of failing.
final class DictionaryTester: ObservableObject {
    struct Rule: Equatable {
        let heard: String
        let written: String
        /// `"global"`, `"learned"`, or the lowercased mode name.
        let scope: String
    }

    struct Report: Equatable {
        let before: String
        let after: String
        let rules: [Rule]
    }

    enum State: Equatable {
        case idle
        case report(Report)
        /// The engine is not running yet, or did not answer.
        case unavailable
        /// The engine refused the text (too long).
        case refused(String)
    }

    typealias Ask = (
        _ command: [String: Any], _ timeout: TimeInterval,
        _ completion: @escaping ([String: Any]?) -> Void
    ) -> String?

    @Published private(set) var state: State = .idle
    @Published var text = "" {
        didSet { if text != oldValue { schedule() } }
    }
    /// The mode to test in, by name; nil tests the Dictionary as it applies
    /// everywhere.
    @Published var mode: String? {
        didSet { if mode != oldValue { schedule() } }
    }

    private let ask: Ask
    private let cancelAsk: (String?) -> Void
    private let debounce: TimeInterval
    private var pending: DispatchWorkItem?
    private var inFlight: String?
    private var generation = 0

    init(
        debounce: TimeInterval = 0.15,
        ask: @escaping Ask = { command, timeout, completion in
            EngineQuery.shared.ask(command, timeout: timeout, completion: completion)
        },
        cancel: @escaping (String?) -> Void = { EngineQuery.shared.cancel($0) }
    ) {
        self.debounce = debounce
        self.ask = ask
        self.cancelAsk = cancel
    }

    deinit {
        pending?.cancel()
        cancelAsk(inFlight)
    }

    /// Ask again after the typing pauses; a question still waiting for its
    /// answer is dropped, so only the newest text can set the result.
    private func schedule() {
        pending?.cancel()
        cancelAsk(inFlight)
        inFlight = nil
        generation += 1
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state = .idle
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.send() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// Asks now. `text` and `mode` changes do this for you.
    func send() {
        pending?.cancel()
        cancelAsk(inFlight)
        generation += 1
        let mine = generation
        var command: [String: Any] = ["cmd": "test_dictionary", "text": text]
        if let mode { command["mode"] = mode }
        inFlight = ask(command, 5) { [weak self] reply in
            guard let self, mine == self.generation else { return }
            self.inFlight = nil
            self.state = Self.state(from: reply)
        }
    }

    static func state(from reply: [String: Any]?) -> State {
        guard let reply else { return .unavailable }
        if let message = reply["error"] as? String { return .refused(message) }
        guard let before = reply["before"] as? String, let after = reply["after"] as? String else {
            return .unavailable
        }
        let rules = (reply["rules"] as? [[String: Any]] ?? []).compactMap { entry -> Rule? in
            guard let heard = entry["heard"] as? String, let written = entry["written"] as? String
            else { return nil }
            return Rule(heard: heard, written: written, scope: entry["scope"] as? String ?? "global")
        }
        return .report(Report(before: before, after: after, rules: rules))
    }
}
