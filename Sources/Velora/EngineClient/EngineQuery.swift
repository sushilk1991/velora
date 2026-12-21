import Foundation

/// One-shot questions to the engine that answer with a single event:
/// the Dictionary tester, writing-backend detection, and the speed test.
/// Main-thread only. A reply after the timeout, or for another asker, is
/// dropped; the completion runs exactly once.
///
///     EngineQuery.shared.ask(["cmd": "test_dictionary", "text": text, "mode": "Agent"]) { reply in
///         guard let reply else { return }      // engine not ready, or no answer in time
///         let after = reply["after"] as? String
///     }
final class EngineQuery {
    static let shared = EngineQuery()

    /// Set once at launch by the app delegate; selftests install their own.
    weak var supervisor: EngineSupervisor?

    private var pending: [String: (completion: ([String: Any]?) -> Void, timeout: DispatchWorkItem)] = [:]
    private var observer: NSObjectProtocol?

    init(supervisor: EngineSupervisor? = nil) {
        self.supervisor = supervisor
        observer = NotificationCenter.default.addObserver(
            forName: .veloraEngineReply, object: nil, queue: .main
        ) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String,
                  let payload = note.userInfo?["payload"] as? [String: Any] else { return }
            self?.finish(id, payload)
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Sends `command` with a fresh `id` and calls back with the reply's
    /// fields, or nil when the engine is not ready or stays silent.
    @discardableResult
    func ask(
        _ command: [String: Any], timeout: TimeInterval = 10,
        completion: @escaping ([String: Any]?) -> Void
    ) -> String? {
        guard let supervisor, supervisor.state == .ready else {
            completion(nil)
            return nil
        }
        let id = UUID().uuidString
        var message = command
        message["id"] = id
        let expiry = DispatchWorkItem { [weak self] in self?.finish(id, nil) }
        pending[id] = (completion, expiry)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: expiry)
        supervisor.send(message)
        return id
    }

    /// Forgets a question whose answer no longer matters (the view closed,
    /// or newer text replaced it). Its completion is not called.
    func cancel(_ id: String?) {
        guard let id, let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
    }

    private func finish(_ id: String, _ payload: [String: Any]?) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.completion(payload)
    }
}
