#if DEBUG && !VELORA_DISTRIBUTION
import AppKit
import SwiftUI

/// Headless renders of the one-page Settings: every section at its real
/// 860 pt page width, the whole page, the Smart Writing backend in each state with
/// a fixture detection reply, a finished and a failed Speed Test, the
/// permissions card with mixed statuses, and Advanced opened. Runs in the
/// snapshot harness's scratch home, so no live setting is touched.
enum SettingsSnapshots {
    /// The 860 pt page width plus 24 pt of canvas on each side.
    private static let width: CGFloat = 908

    /// `VELORA_SNAPSHOT_ONLY=settings`: a model of its own on fixture data.
    @MainActor
    static func renderOnly(into dir: URL) {
        let dictionary = DictionaryRepository(deviceID: "snapshot-settings")
        let model = SettingsModel(
            supervisor: nil, dictionary: dictionary,
            dictionarySync: ICloudDictionarySync(repository: dictionary))
        markEngineReady(model)
        model.availableUpdate = nil
        model.updateCheckStatus = SettingsModel.statusAfterSuccessfulUpdateCheck(
            availableUpdate: nil, currentVersion: VeloraAppInfo.shortVersion)
        render(model: model, into: dir)

        // The engine has not reported yet (starting, or not running): rows the
        // user cannot pick dim, the selected one must still read as selected.
        let stale = SettingsModel(
            supervisor: nil, dictionary: dictionary,
            dictionarySync: ICloudDictionarySync(repository: dictionary))
        page(stale, sections: [.models], expanded: false, name: "settings-section-models-stale", dir: dir)
    }

    /// A running engine with both models loaded, as a real user's page shows.
    /// Without it the model rows are disabled and drawn dimmed, which is the
    /// "engine not ready" state rather than the page's normal look.
    @MainActor
    static func markEngineReady(_ model: SettingsModel) {
        func item(_ id: String, kind: String) -> [String: Any] {
            ["model": id, "kind": kind, "revision": NSNull(), "attempt": "snapshot", "state": "ready",
             "bytes_received": 1, "bytes_total": 1, "retry_index": 0, "retry_at": NSNull(),
             "error": NSNull(), "resume": "none", "retry_allowed": false, "restart_allowed": false,
             "active_model": id]
        }
        model.downloads.connect()
        _ = model.downloads.apply(DownloadSnapshot.parse([
            "event": "download_status", "schema": 1, "engine_id": "snapshot-settings",
            "sequence": 1, "snapshot": true,
            "downloads": [item(AppConfig.shared.sttModel, kind: "stt"),
                          item(CleanupModel.recommendedFastID, kind: "cleanup")],
        ])!)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    }

    @MainActor
    static func render(model: SettingsModel, into dir: URL) {
        for section in SettingsSection.allCases {
            page(model, sections: [section], expanded: false, name: "settings-section-\(section.rawValue)", dir: dir)
        }
        page(model, sections: [.advanced], expanded: true, name: "settings-section-advanced-open", dir: dir)
        page(model, sections: SettingsSection.allCases, expanded: false, name: "settings-page-tall", dir: dir)

        // A cleared recorder is the off state: Proofread shows "Not set".
        let wasOn = model.proofreadEnabled
        model.proofreadEnabled = false
        page(model, sections: [.shortcuts], expanded: false, name: "settings-shortcuts-cleared", dir: dir)
        model.proofreadEnabled = wasOn

        // Stored-on older shortcuts get their rows and the quiet helper line.
        let secondWas = model.secondDictationEnabled
        let sendWas = model.dictateAndSendEnabled
        model.secondDictationEnabled = true
        model.dictateAndSendEnabled = true
        page(model, sections: [.shortcuts], expanded: false, name: "settings-shortcuts-older", dir: dir)
        model.secondDictationEnabled = secondWas
        model.dictateAndSendEnabled = sendWas

        permissions(into: dir)
        backend(model, into: dir)
    }

    // MARK: Page and sections

    @MainActor
    private static func page(
        _ model: SettingsModel, sections: [SettingsSection], expanded: Bool, name: String, dir: URL
    ) {
        let content = SettingsPageContent(
            model: model, advancedExpanded: .constant(expanded),
            openSetupAssistant: {}, sections: sections)
        capture(content, name: name, dir: dir, settle: sections.contains(.models) ? 1.0 : 0.5)
    }

    // MARK: Permissions

    @MainActor
    private static func permissions(into dir: URL) {
        let mixed: (PermissionKind) -> PermissionStatus = { kind in
            switch kind {
            case .microphone: return .granted
            case .accessibility: return .needed
            case .inputMonitoring: return .denied
            case .systemAudio: return .onUse
            }
        }
        capture(PermissionsCard(readStatus: mixed, isDevelopmentBuild: true),
                name: "settings-permissions-mixed", dir: dir)
        capture(PermissionsCard(readStatus: { _ in .granted }, isDevelopmentBuild: false),
                name: "settings-permissions-granted", dir: dir)
    }

    // MARK: Smart Writing backend

    @MainActor
    private static func backend(_ model: SettingsModel, into dir: URL) {
        func fixture(_ detection: [String: Any]) -> WritingBackendFixture {
            let fixture = WritingBackendFixture()
            fixture.model.appear()
            fixture.reply(to: "detect_cleanup_backends", detection)
            return fixture
        }
        func card(_ fixture: WritingBackendFixture) -> some View {
            WritingBackendView(backend: fixture.model, localStateCaption: "Loaded") { EmptyView() }
        }

        let rich = fixture(WritingBackendFixture.richDetection)
        defer { rich.remove() }
        capture(ModelSettingsView(model: model, backend: rich.model, speechExpanded: true),
                name: "settings-backend-onmac", dir: dir, settle: 1.0)

        // The Action Mode planner on Ollama, with its models listed.
        let planner = ActionBrain(backend: .ollama)
        capture(VStack(spacing: 0) { ActionBrainRows(brain: .constant(planner), query: rich.query) },
                name: "settings-action-planner", dir: dir) {
            rich.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)
        }
        let ran = ActionTrace(
            id: "1", command: "reply saying I'm 5 min late", status: .completed, reason: "",
            steps: ["Type 14 characters into “Message Priya” · 210 ms", "Press ⏎ · 95 ms"], totalMs: 2_900,
            planning: "1 plan by ollama:deepseek-v4.1-flash:1214-cloud, first step after 1.6 s")
        let missed = ActionTrace(
            id: "2", command: "export the plan as a PDF", status: .failed, reason: "no menu item File > Export as PDF",
            steps: [], totalMs: 6_100, planning: "")
        capture(ActionTraceRows(load: { [ran, missed] }, expanded: true, open: "1"),
                name: "settings-action-traces", dir: dir)

        // A pick only changes the card, and the card's own appear resets it,
        // so unconfirmed states are set once the card is on screen.
        let cloud = "deepseek-v4.1-flash:1214-cloud"
        capture(card(rich), name: "settings-backend-ollama-cloud-confirm", dir: dir) { rich.model.choose(.ollama) }
        rich.model.turnOn()
        capture(card(rich), name: "settings-backend-ollama-cloud", dir: dir)
        capture(card(rich), name: "settings-backend-ollama-cloud-switch", dir: dir) {
            rich.model.chooseOllama(model: "glm-5.3-flash:cloud")
        }

        rich.model.chooseOllama(model: "llama3.2:3b")  // local: saved at once
        capture(card(rich), name: "settings-backend-ollama-local", dir: dir)

        rich.model.chooseOllama(model: cloud)
        rich.model.turnOn()
        // The finished test lands after the card has appeared (appear resets it).
        let finished = NSHostingView(rootView: card(rich).padding(24).frame(width: width)
            .background(VeloraPanel.canvas))
        stage(finished, name: "settings-backend-speedtest-running", dir: dir) {
            rich.model.runSpeedTest()
        }
        write(finished, name: "settings-backend-speedtest-running", dir: dir)
        rich.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "ok": true, "ms": 691,
            "text": "Can we move the standup to ten, and I\u{2019}ll send the notes after?", "error": NSNull(),
        ])
        write(finished, name: "settings-backend-speedtest-done", dir: dir)

        rich.model.runSpeedTest()
        rich.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "ok": false, "ms": 3000, "text": "",
            "error": "error:ConnectionError",
        ])
        write(finished, name: "settings-backend-speedtest-failed", dir: dir)

        capture(card(rich), name: "settings-backend-cli-confirm", dir: dir) { rich.model.choose(.cli) }
        rich.model.turnOn()
        capture(card(rich), name: "settings-backend-cli", dir: dir)

        // Inert choices are not saved, so the card's own appear would reset
        // them: pick after the card is on screen.
        let bare = fixture(WritingBackendFixture.ollamaDown)
        defer { bare.remove() }
        capture(card(bare), name: "settings-backend-ollama-down", dir: dir) { bare.model.choose(.ollama) }
        capture(card(bare), name: "settings-backend-cli-none", dir: dir) { bare.model.choose(.cli) }
    }

    // MARK: Drawing

    @MainActor
    private static func capture<V: View>(
        _ view: V, name: String, dir: URL, settle: TimeInterval = 0.5, after: () -> Void = {}
    ) {
        let hosting = NSHostingView(rootView: view.padding(24).frame(width: width)
            .background(VeloraPanel.canvas))
        stage(hosting, name: name, dir: dir, settle: settle, action: after)
        write(hosting, name: name, dir: dir)
    }

    /// Lays the view out in an offscreen window at its fitting height and
    /// runs `action` once SwiftUI has appeared.
    @MainActor
    private static func stage(
        _ view: NSHostingView<some View>, name: String, dir: URL, settle: TimeInterval = 0.5,
        action: () -> Void
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = VeloraPanel.canvasColor
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: width, height: 800)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: settle))
        action()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        view.layoutSubtreeIfNeeded()
        let height = ceil(view.fittingSize.height)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.setContentSize(NSSize(width: width, height: height))
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        windows.append(window)
    }

    /// Offscreen windows stay alive for the run so a staged view can be drawn again.
    private static var windows: [NSWindow] = []

    @MainActor
    private static func write(_ view: NSView, name: String, dir: URL) {
        // The card may have grown since it was staged (a finished Speed Test).
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let height = ceil(view.fittingSize.height)
        if height != view.frame.height {
            view.window?.setContentSize(NSSize(width: width, height: height))
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            NSLog("Velora: settings snapshot failed for %@", name)
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent("\(name).png"))
    }
}
#endif
