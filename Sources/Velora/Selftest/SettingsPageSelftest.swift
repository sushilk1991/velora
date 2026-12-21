// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation
import SwiftUI

/// The Smart Writing backend model on a fake supervisor and a scratch
/// config.json: nothing here touches the live `AppConfig.shared`.
final class WritingBackendFixture {
    private final class Log { var commands: [[String: Any]] = [] }

    let directory: URL
    let config: AppConfig
    let supervisor: EngineSupervisor
    let query: EngineQuery
    let model: WritingBackendModel
    private let log = Log()

    var commands: [[String: Any]] { log.commands }
    var reloads: Int { commands.filter { $0["cmd"] as? String == "reload_config" }.count }

    /// `configJSON` is written to the scratch config.json first, like a hand edit.
    init(configJSON: String? = nil) {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-settings-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let engineConfig = directory.appendingPathComponent("config.json")
        if let configJSON { try! Data(configJSON.utf8).write(to: engineConfig) }
        let defaults = UserDefaults(suiteName: "velora-settings-\(UUID().uuidString)")!
        config = AppConfig(
            defaults: defaults, settingsFileURL: directory.appendingPathComponent("settings.json"),
            engineConfigURL: engineConfig, registerDefaults: false)
        let log = log
        supervisor = EngineSupervisor.forSelftest(
            commandSink: { log.commands.append($0) }, readyOverride: { true }, restartSink: {})
        supervisor.simulateState(.ready)
        query = EngineQuery(supervisor: supervisor)
        let supervisor = supervisor
        model = WritingBackendModel(
            config: config, query: query,
            reload: { supervisor.send(["cmd": "reload_config"]) })
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// The `id` of the last command with this name, for answering it.
    func lastID(of cmd: String) -> String? {
        commands.last { $0["cmd"] as? String == cmd }?["id"] as? String
    }

    /// Delivers the engine's reply to the pending question.
    func reply(to cmd: String, _ payload: [String: Any]) {
        guard let id = lastID(of: cmd) else { return }
        NotificationCenter.default.post(
            name: .veloraEngineReply, object: nil, userInfo: ["id": id, "payload": payload])
    }

    /// What `detect_cleanup_backends` answers on a Mac with Ollama running
    /// (one cloud model, two local) and two agent CLIs installed.
    static let richDetection: [String: Any] = [
        "event": "cleanup_backends",
        "ollama": [
            "available": true,
            "recommended": "deepseek-v4.1-flash:1214-cloud",
            "models": [
                ["name": "glm-5.3-flash:cloud", "cloud": true, "size": 317],
                ["name": "deepseek-v4.1-flash:1214-cloud", "cloud": true, "size": 402],
                ["name": "llama3.2:3b", "cloud": false, "size": 2_019_393_189],
                ["name": "qwen3:8b", "cloud": false, "size": 5_225_388_320],
            ],
        ] as [String: Any],
        "clis": [
            ["name": "claude", "path": "/usr/local/bin/claude"],
            ["name": "codex", "path": "/opt/homebrew/bin/codex"],
        ],
    ]

    static let ollamaDown: [String: Any] = [
        "event": "cleanup_backends",
        "ollama": ["available": false, "recommended": NSNull(), "models": [[String: Any]]()] as [String: Any],
        "clis": [[String: Any]](),
    ]
}

extension Selftest {

    // MARK: - Suite entry point

    static func testSettingsPage() {
        testSettingsSections()
        testWritingBackendDetection()
        testWritingBackendNeverSwitchesUnasked()
        testWritingBackendReadsConfigEachTime()
        testWritingBackendSpeedTest()
        testPermissionsCard()
        testDictationLanguageChoice()
        testLegacyShortcuts()
    }

    // MARK: - Page

    private static func testSettingsSections() {
        expect(
            SettingsSection.allCases == [
                .shortcuts, .microphone, .models, .output, .permissions, .updates, .advanced,
            ],
            "the Settings page runs Shortcuts, Microphone, Models, Output, Permissions, Updates, Advanced")
        expect(
            Set(SettingsSection.allCases.map(\.title)).count == SettingsSection.allCases.count,
            "every Settings section has its own title")
    }

    // MARK: - Smart Writing backend

    private static let cloudModel = "deepseek-v4.1-flash:1214-cloud"
    private static let defaults = AppConfig.WritingBackend()

    /// Detection reply → one grouped menu, the recommended model preselected,
    /// the cloud line shown, and nothing written to config.
    private static func testWritingBackendDetection() {
        let fixture = WritingBackendFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.appear()
        expect(fixture.commands.contains { $0["cmd"] as? String == "detect_cleanup_backends" },
               "the section asks the engine to detect backends when it first appears")
        model.appear()
        expect(fixture.commands.filter { $0["cmd"] as? String == "detect_cleanup_backends" }.count == 1,
               "detection does not run again when the section re-appears")
        fixture.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)
        guard let detection = model.detection else {
            expect(false, "the detection reply is parsed"); return
        }
        expect(detection.ollamaRunning && detection.models.count == 4 && detection.clis.map(\.name) == ["claude", "codex"],
               "detection keeps Ollama's models and the installed CLIs")
        expect(model.viewed == .local && fixture.config.writingBackend == defaults && fixture.reloads == 0,
               "a detection reply writes nothing and reloads nothing")

        let items = WritingBackendView<EmptyView>.ollamaItems(detection, selected: cloudModel)
        expect(items.map(\.sectionTitle) == ["Ollama Cloud", nil, "Ollama Local", nil],
               "the model menu groups Ollama Cloud, then Ollama Local")
        expect(items.map(\.value) == [
                "glm-5.3-flash:cloud", cloudModel, "llama3.2:3b", "qwen3:8b"],
               "cloud models come first in the menu, each group in the engine's order")

        // The Ollama segment alone: preselected, shown, not saved.
        model.choose(.ollama)
        expect(model.ollamaSelection == cloudModel && model.ollamaSelectionIsCloud,
               "the engine's recommended cloud model is preselected when none is saved")
        expect(model.targetLine?.text == "Sends your dictated text to Ollama Cloud. Audio stays on this Mac."
                && model.showsTurnOn && !model.isOn,
               "a cloud model shows the always-visible cloud line and waits for Turn On")
        expect(fixture.config.writingBackend == defaults && fixture.reloads == 0,
               "clicking the Ollama segment writes nothing")
        model.disappear(); model.appear()
        expect(model.viewed == .local && fixture.config.writingBackend == defaults,
               "leaving with an unconfirmed selection discards it")
        model.choose(.ollama)
        model.runSpeedTest()
        fixture.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "ok": true, "ms": 700, "text": "Hello.", "error": NSNull(),
        ])
        model.detect()
        fixture.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)
        expect(fixture.config.writingBackend == defaults && fixture.reloads == 0,
               "a Speed Test, a Refresh and a detection reply never write config")

        model.turnOn()
        let on = fixture.config.writingBackend
        expect(on.backend == "ollama" && on.ollamaModel == cloudModel && on.cli == defaults.cli
                && fixture.reloads == 1 && model.isOn && !model.showsTurnOn,
               "Turn On writes exactly the backend and the shown model, and reloads the engine")

        // While on, a different cloud model waits for its own Turn On.
        model.chooseOllama(model: "glm-5.3-flash:cloud")
        expect(fixture.config.writingBackend.ollamaModel == cloudModel && fixture.reloads == 1
                && model.showsTurnOn
                && model.inUseNote == "Using \(cloudModel) until you turn this on.",
               "another cloud model keeps the confirmed one saved and says which is in use")
        model.turnOn()
        expect(fixture.config.writingBackend.ollamaModel == "glm-5.3-flash:cloud" && model.isOn
                && model.inUseNote == nil,
               "turning the new cloud model on saves it")

        // A local Ollama model never leaves the Mac, so it saves at once.
        model.chooseOllama(model: "llama3.2:3b")
        expect(fixture.config.writingBackend.ollamaModel == "llama3.2:3b" && !model.ollamaSelectionIsCloud
                && model.targetLine?.text == "Runs in Ollama on this Mac." && model.isOn,
               "a local Ollama model saves at once and reads \"Runs in Ollama on this Mac.\"")

        // CLI: shown and preselected, saved only by Turn On.
        model.choose(.cli)
        expect(model.cliSelection?.name == "claude"
                && model.targetLine?.text == "Sends your dictated text to Claude. Audio stays on this Mac."
                && fixture.config.writingBackend.backend == "ollama",
               "the CLI segment preselects the first tool and saves nothing")
        model.chooseCLI("codex")
        expect(model.targetLine?.text == "Sends your dictated text to Codex. Audio stays on this Mac."
                && fixture.config.writingBackend.backend == "ollama"
                && model.inUseNote == "Using llama3.2:3b until you turn this on.",
               "picking a tool saves nothing and names what is still in use")
        model.turnOn()
        expect(fixture.config.writingBackend.backend == "cli" && fixture.config.writingBackend.cli == "codex"
                && fixture.config.writingBackend.ollamaModel == "llama3.2:3b" && model.isOn,
               "Turn On saves exactly the backend and the tool")

        model.choose(.local)
        expect(fixture.config.writingBackend.backend == "local" && model.targetLine == nil,
               "clicking On Mac saves local at once")
    }

    /// Ollama down or no CLI: the card shows it and writes nothing, even for
    /// a click made before detection answered.
    private static func testWritingBackendNeverSwitchesUnasked() {
        let fixture = WritingBackendFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.appear()
        model.choose(.ollama)  // before detection answered
        fixture.reply(to: "detect_cleanup_backends", WritingBackendFixture.ollamaDown)
        expect(model.viewed == .ollama && fixture.config.writingBackend == defaults && fixture.reloads == 0,
               "Ollama not running: the choice shows but On Mac stays saved")
        expect(!model.canRunSpeedTest && model.targetLine == nil && !model.showsTurnOn,
               "an inert Ollama has nothing to time and nothing to turn on")
        model.choose(.cli)
        expect(model.cliSelection == nil && model.targetLine == nil && fixture.config.writingBackend == defaults,
               "no CLI found: nothing to select and nothing saved")
        model.runSpeedTest()
        expect(!fixture.commands.contains { $0["cmd"] as? String == "benchmark_cleanup" },
               "the Speed Test does not start without a tool to time")

        // A click before detection, then a reply that makes the target usable.
        let late = WritingBackendFixture()
        defer { late.remove() }
        late.model.appear()
        late.model.choose(.ollama)
        late.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)
        expect(late.config.writingBackend == defaults && late.reloads == 0 && late.model.showsTurnOn,
               "a detection reply after a click writes nothing and waits for Turn On")

        // The saved target stays as written when it is no longer detected.
        let gone = WritingBackendFixture(configJSON: """
            {"cleanup_backend":"ollama","cleanup_ollama_model":"\(cloudModel)"}
            """)
        defer { gone.remove() }
        gone.model.appear()
        gone.reply(to: "detect_cleanup_backends", WritingBackendFixture.ollamaDown)
        expect(gone.model.saved.backend == "ollama" && gone.reloads == 0,
               "a saved target that is no longer detected is left as written")
    }

    /// config.json is hand-edited: the section reads it again every time it appears.
    private static func testWritingBackendReadsConfigEachTime() {
        let fixture = WritingBackendFixture(configJSON: """
            {"cleanup_backend":"ollama","cleanup_ollama_model":"qwen3:8b","cleanup_cli":"pi"}
            """)
        defer { fixture.remove() }
        fixture.model.appear()
        expect(fixture.model.viewed == .ollama && fixture.model.saved.ollamaModel == "qwen3:8b",
               "the saved backend and model come from config.json")
        fixture.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)
        expect(fixture.model.ollamaSelection == "qwen3:8b" && fixture.model.isOn,
               "a saved model wins over the recommendation and shows as on")
        expect(fixture.reloads == 0, "reading the saved choice reloads nothing")
        let items = WritingBackendView<EmptyView>.ollamaItems(
            fixture.model.detection!, selected: "an-unlisted:model")
        expect(items.last?.value == "an-unlisted:model",
               "a hand-written model Ollama does not list stays visible in the menu")

        let editor = AppConfig(
            defaults: UserDefaults(suiteName: "velora-settings-\(UUID().uuidString)")!,
            settingsFileURL: fixture.directory.appendingPathComponent("settings.json"),
            engineConfigURL: fixture.directory.appendingPathComponent("config.json"),
            registerDefaults: false)
        var edited = editor.writingBackend
        edited.backend = "local"
        editor.writingBackend = edited
        fixture.model.appear()
        expect(fixture.model.viewed == .local && fixture.model.saved.backend == "local",
               "a hand edit shows the next time the section appears")
    }

    private static func testWritingBackendSpeedTest() {
        let fixture = WritingBackendFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.appear()
        fixture.reply(to: "detect_cleanup_backends", WritingBackendFixture.richDetection)

        // Local: runs without a model name and saves nothing.
        model.runSpeedTest()
        let local = fixture.commands.last { $0["cmd"] as? String == "benchmark_cleanup" }
        expect(local?["backend"] as? String == "local" && local?["model"] == nil
                && model.speedTest == .running,
               "the Speed Test asks for the viewed backend and shows it running")
        model.runSpeedTest()
        expect(fixture.commands.filter { $0["cmd"] as? String == "benchmark_cleanup" }.count == 1,
               "a second press while it runs does nothing")
        fixture.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "backend": "local", "ok": true, "ms": 691,
            "text": "Can we move the standup to ten?", "error": NSNull(),
        ])
        expect(model.speedTest == .done(time: "0.7 s", sample: "Can we move the standup to ten?"),
               "a finished test shows the time and the cleaned sample")

        // Ollama: the saved choice is not needed to test it.
        model.choose(.ollama)
        model.runSpeedTest()
        let ollama = fixture.commands.last { $0["cmd"] as? String == "benchmark_cleanup" }
        expect(ollama?["backend"] as? String == "ollama"
                && ollama?["model"] as? String == "deepseek-v4.1-flash:1214-cloud",
               "the Speed Test names the Ollama model it times")
        fixture.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "ok": false, "ms": 3000, "text": "",
            "error": "error:ConnectionError",
        ])
        expect(model.speedTest == .failed("Not signed in or not responding"),
               "a failed Ollama test gives a plain reason, never the raw code")

        model.choose(.cli)
        model.runSpeedTest()
        fixture.reply(to: "benchmark_cleanup", [
            "event": "cleanup_benchmark", "ok": false, "ms": 30000, "text": "", "error": "timeout",
        ])
        expect(model.speedTest == .failed("Timed out"), "a timeout reads \"Timed out\"")

        expect(WritingBackendModel.plainReason("cli_not_found", backend: .cli, toolTitle: "Codex") == "Codex isn\u{2019}t installed"
                && WritingBackendModel.plainReason("empty_output", backend: .cli, toolTitle: nil) == "Returned nothing"
                && WritingBackendModel.plainReason("rewrite_ratio_high(2.10)", backend: .cli, toolTitle: nil) == "Didn\u{2019}t respond"
                && WritingBackendModel.plainReason("Velora is busy. Try again in a moment.", backend: .local, toolTitle: nil)
                    == "Velora is busy. Try again in a moment.",
               "engine reason codes become plain sentences")
        expect(WritingBackendModel.outcome(nil, backend: .ollama, toolTitle: nil) == .failed("Timed out"),
               "no reply in 45 s reads \"Timed out\"")
        expect(WritingBackendModel.duration(ms: 691) == "0.7 s" && WritingBackendModel.duration(ms: 12_400) == "12 s"
                && WritingBackendModel.duration(ms: 30) == "<0.1 s",
               "durations read in seconds")
        expect(fixture.config.writingBackend == defaults && fixture.reloads == 0,
               "running Speed Tests on Ollama and CLI saved nothing")
    }

    // MARK: - Permissions

    private static func testPermissionsCard() {
        expect(
            PermissionKind.allCases == [.microphone, .accessibility, .inputMonitoring, .systemAudio],
            "the permissions card lists Microphone, Accessibility, Input Monitoring, System Audio")
        typealias Card = PermissionsCard
        expect(Card.action(for: .granted, asked: false) == .none
                && Card.action(for: .needed, asked: false) == .grant
                && Card.action(for: .needed, asked: true) == .openSystemSettings
                && Card.action(for: .denied, asked: false) == .openSystemSettings
                && Card.action(for: .onUse, asked: false) == .openSystemSettings,
               "Grant while the system can still prompt, Open System Settings once it cannot")
        // The card renders a fixture of mixed statuses with a word on every pill.
        let card = NSHostingView(rootView: PermissionsCard(readStatus: { kind in
            switch kind {
            case .microphone: return .granted
            case .accessibility: return .needed
            case .inputMonitoring: return .denied
            case .systemAudio: return .onUse
            }
        }, isDevelopmentBuild: false).frame(width: SettingsPageContent.columnWidth))
        let size = card.fittingSize
        expect(size.width <= SettingsPageContent.columnWidth && size.height > 200,
               "the permissions card fits the 860 pt page width")
        expect(SettingsPageContent.columnWidth == 860, "the page is up to 860 pt wide, leading-aligned")
        let live = Permissions.status(of: .microphone)
        expect([.granted, .needed, .denied].contains(live),
               "the microphone status is one of Granted, Needed, Denied")
    }

    // MARK: - Older shortcuts

    private static func scratchConfig() -> (AppConfig, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-legacy-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = AppConfig(
            defaults: UserDefaults(suiteName: "velora-legacy-\(UUID().uuidString)")!,
            settingsFileURL: directory.appendingPathComponent("settings.json"),
            engineConfigURL: directory.appendingPathComponent("config.json"),
            registerDefaults: false)
        return (config, directory)
    }

    /// The second dictation shortcut and Dictate and send fire while stored
    /// on, so Settings shows a recorder for each only then, clearing turns the
    /// stored feature off, and nothing is migrated or reset.
    private static func testLegacyShortcuts() {
        let (config, directory) = scratchConfig()
        defer { try? FileManager.default.removeItem(at: directory) }
        func shown() -> ShortcutRowsShown {
            ShortcutRowsShown(
                dictateAndSend: config.dictateAndSendEnabled,
                secondDictation: config.secondDictationEnabled)
        }
        let none = ShortcutRowsShown(dictateAndSend: false, secondDictation: false)
        config.secondDictationEnabled = false
        config.dictateAndSendEnabled = false
        expect(shown() == none && config.activeDictateAndSendHotkey == nil,
               "no row for either shortcut while both are off")

        let secondKey = config.secondDictationHotkey
        config.secondDictationEnabled = true
        expect(shown() == .init(dictateAndSend: false, secondDictation: true),
               "a stored-on second dictation shortcut shows its row")
        config.dictateAndSendEnabled = true
        expect(shown() == .init(dictateAndSend: true, secondDictation: true),
               "a stored-on Dictate and send shortcut shows its row too")

        // Clearing a recorder is `enabled = false`; the key stays stored.
        let sendKey = config.dictateAndSendHotkey
        config.dictateAndSendEnabled = false
        expect(shown() == .init(dictateAndSend: false, secondDictation: true)
                && config.activeDictateAndSendHotkey == nil && config.dictateAndSendHotkey == sendKey,
               "clearing Dictate and send turns it off, keeps its key, and drops its row")
        config.secondDictationEnabled = false
        expect(shown() == none && config.secondDictationHotkey == secondKey,
               "clearing the second shortcut turns it off and keeps its key")

        // Reset (dictation defaults) never turns either one on.
        config.dictateAndSendEnabled = false
        config.secondDictationEnabled = false
        _ = try? config.restoreDictationShortcutDefaults()
        expect(shown() == none,
               "Reset does not re-enable an older shortcut")
    }

    // MARK: - Language

    private static func testDictationLanguageChoice() {
        typealias Choice = DictationLanguageChoice
        expect(Choice.current(language: "auto", scope: "multilingual") == .init(language: "auto", englishOnly: false)
                && Choice.current(language: "hi", scope: "multilingual") == .init(language: "hi", englishOnly: false)
                && Choice.current(language: "auto", scope: "english") == .init(language: "en", englishOnly: true),
               "the one language menu reads the saved language and scope")
        expect(Choice.title(Choice.current(language: "en", scope: "english")) == "English only"
                && Choice.title(.init(language: "en", englishOnly: false)) == "English"
                && Choice.title(.init(language: "auto", englishOnly: false)) == "Auto-detect",
               "the language menu names Auto-detect, English only and English")
        let items = Choice.menuItems(current: .init(language: "auto", englishOnly: false))
        expect(items.first?.title == "Auto-detect" && items.dropFirst().first?.title == "English only"
                && Set(items.map(\.value)).count == items.count,
               "the menu starts Auto-detect, English only, then one entry per language, no duplicates")
        expect(Choice.menuItems(current: .init(language: "en", englishOnly: false))
                .contains { $0.title == "English" },
               "English on the multilingual models stays visible when it is the saved choice")
    }
}
#endif
