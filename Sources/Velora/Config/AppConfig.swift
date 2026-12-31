import Darwin
import Foundation

/// How the hotkey drives recording.
enum HotkeyMode: String, Codable, CaseIterable, Identifiable {
    /// Hold to talk; release to transcribe. A quick tap locks recording on;
    /// the next tap ends it.
    case hold
    /// Each press toggles recording on/off.
    case toggle

    var id: String { rawValue }
    /// Segmented-control label, Title Case like a tab (DESIGN.md §5).
    var displayName: String { self == .hold ? "Hold to Talk" : "Press to Toggle" }
}

/// Where the HUD capsule sits on screen. `custom` is set when the user drags
/// the HUD; its origin is stored separately in `AppConfig.hudCustomOrigin`.
/// Corner presets exist so the pill can live permanently somewhere that never
/// collides with other dictation HUDs (Wispr Flow owns bottom-center).
enum HUDPosition: String, Codable, CaseIterable, Identifiable {
    case bottomCenter, bottomLeft, bottomRight, topCenter, topLeft, topRight, custom
    var id: String { rawValue }
}

/// A speech-to-text model the engine can run. The engine owns downloads;
/// the app only selects the active model.
struct STTModel: Identifiable, Equatable {
    let id: String
    let displayName: String
    let size: String
    let speed: String
    let languages: String

    // Fallback catalog. The live
    // picker is driven by the engine's registry (status.models); this list
    // must stay ordered to match it — Qwen3-ASR is the default. See
    // engine/src/velora_engine/models.py and docs/research/stt-multilingual-decision.md.
    static let all: [STTModel] = [
        STTModel(
            id: "mlx-community/Qwen3-ASR-1.7B-4bit",
            displayName: "Qwen3-ASR", size: "1.6 GB", speed: "Fast",
            languages: "30 languages and bilingual code-switching. For Macs with 16 GB or more"
        ),
        STTModel(
            id: "mlx-community/Qwen3-ASR-0.6B-8bit",
            displayName: "Qwen3-ASR Fast", size: "1.0 GB", speed: "Faster",
            languages: "30 languages and bilingual code-switching. Fits Macs with 8 GB"
        ),
        STTModel(
            id: "mlx-community/Qwen3-ASR-1.7B-5bit",
            displayName: "Qwen3-ASR Max Accuracy", size: "1.8 GB", speed: "Fast",
            languages: "Highest Qwen3-ASR accuracy. 30 languages and bilingual code-switching"
        ),
        STTModel(
            id: cohereNanoID,
            displayName: "Cohere Transcribe 2 Nano", size: "0.34 GB", speed: "Instant",
            languages: "Fastest and most accurate for English and 13 European/Asian languages (~35 ms, 340 MB). For Hindi/Hinglish or custom dictionary hotwords, use Qwen3-ASR."
        ),
        STTModel(
            id: "mlx-community/whisper-large-v3-turbo",
            displayName: "Whisper Turbo",
            size: "1.6 GB", speed: "Fast", languages: "99 languages, including Hindi"
        ),
        STTModel(
            id: "handy-computer/whisper-large-v3-turbo-gguf",
            displayName: "Whisper Turbo Q8 (Experimental)",
            size: "0.9 GB", speed: "Faster", languages: "99 languages, still in testing"
        ),
        STTModel(
            id: "mlx-community/parakeet-tdt-0.6b-v3:int8",
            displayName: "Parakeet v3 Fast (8-bit)",
            size: "0.7 GB", speed: "Fast", languages: "English and 24 European languages"
        ),
        STTModel(
            id: "mlx-community/parakeet-tdt-0.6b-v3",
            displayName: "Parakeet v3",
            size: "2.5 GB", speed: "Fastest (live streaming)", languages: "English and 24 European languages"
        ),
        STTModel(
            id: tinyASRPrefix + "hi", displayName: "TinyASR Hindi", size: "0.03 GB", speed: "Instant",
            languages: "Hindi and Hinglish only. More accurate and faster than Qwen3-ASR in our tests, and keeps English words in English letters. Drops speech that is mostly English."
        ),
        STTModel(
            id: tinyASRPrefix + "ru", displayName: "TinyASR Russian", size: "0.03 GB", speed: "Instant",
            languages: "Russian only. More accurate and faster than Qwen3-ASR in our tests. Uses about 0.3 GB of memory."
        ),
        STTModel(
            id: tinyASRPrefix + "es", displayName: "TinyASR Spanish", size: "0.03 GB", speed: "Instant",
            languages: "Spanish only. The smallest download, and uses about 0.4 GB of memory. Cohere Transcribe 2 Nano makes fewer mistakes."
        ),
        STTModel(
            id: tinyASRPrefix + "de", displayName: "TinyASR German", size: "0.03 GB", speed: "Instant",
            languages: "German only. The smallest download, and uses about 0.3 GB of memory. Cohere Transcribe 2 Nano makes fewer mistakes."
        ),
    ]

    /// The speech model a fresh install gets for a dictation language scope,
    /// tiered by RAM. Mirrors `models.recommended_stt_model` in the engine —
    /// the same duplication contract as `all` above: the engine is the
    /// authority (its status reply carries `recommended_stt_model`); this
    /// copy serves the onboarding step, which runs before the first status
    /// reply lands.
    static func recommended(languageScope: String, ramGB: Double) -> String {
        let scope = ["english", "multilingual"].contains(languageScope) ? languageScope : "multilingual"
        switch scope {
        case "english":
            return cohereNanoID
        default:
            return ramGB >= 16
                ? "mlx-community/Qwen3-ASR-1.7B-4bit"
                : "mlx-community/Qwen3-ASR-0.6B-8bit"
        }
    }

    /// Cohere Transcribe 2 Nano, Q4_K_M GGUF: the English-only default. The
    /// engine registry (`models.py`) carries the same ID.
    static let cohereNanoID = "handy-computer/cohere-transcribe-2.0-nano-gguf:Q4_K_M"

    /// TinyASR packs, one catalog entry per language. An entry always decodes
    /// its own language, whatever the dictation language setting says.
    static let tinyASRPrefix = "TelegramMessenger/TinyASR:"

    /// Current-generation speech models: any Qwen3-ASR tier, Cohere Nano or a
    /// TinyASR pack. Anything else (Whisper, Parakeet) predates them.
    static func isCurrentGeneration(_ id: String) -> Bool {
        let resolved = superseded[id] ?? id
        return resolved.hasPrefix("mlx-community/Qwen3-ASR-")
            || resolved.hasPrefix("handy-computer/cohere-transcribe-")
            || resolved.hasPrefix(tinyASRPrefix)
    }

    static var defaultID: String {
        recommended(languageScope: "multilingual", ramGB: physicalRAMGB)
    }

    /// Catalog IDs a later build replaced; a saved choice reads as its
    /// successor. Mirrors `models.SUPERSEDED_STT_MODELS` in the engine.
    static let superseded = [
        "mlx-community/Qwen3-ASR-1.7B-8bit": "mlx-community/Qwen3-ASR-1.7B-5bit",
    ]

    /// Speech models the picker no longer offers. Mirrors
    /// `models.REMOVED_STT_MODELS` in the engine.
    static let retired: Set<String> = [
        "ggerganov/whisper.cpp:ggml-tiny.en", "ggerganov/whisper.cpp:ggml-base.en",
        "ggerganov/whisper.cpp:ggml-base", "ggerganov/whisper.cpp:ggml-small.en",
        "ConwayResearch/Underdog-Bark-3.0", "ConwayResearch/Underdog-Bark-3.0-Clean",
        "ConwayResearch/Underdog-Bark-3.0:coreml-ane",
        "mlx-community/whisper-large-v3-mlx", "mlx-community/whisper-large-v3-turbo-q4",
        "knownsense/whisper-hindi-apex-mlx",
        "mlx-community/parakeet-tdt-0.6b-v2", "mlx-community/parakeet-tdt-0.6b-v2:int8",
    ]

    /// A saved choice as the app and engine should read it: a retired model
    /// becomes the scope-and-RAM recommendation (the engine applies the same
    /// rule to config.json); a superseded one reads as its successor.
    static func resolved(_ saved: String, languageScope: String, ramGB: Double) -> String {
        retired.contains(saved)
            ? recommended(languageScope: languageScope, ramGB: ramGB)
            : (superseded[saved] ?? saved)
    }

    static var physicalRAMGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    }
}

/// A Smart Writing (cleanup) model the app names before the engine's first
/// status reply. Same duplication contract as `STTModel.all`: the engine
/// registry (`engine/src/velora_engine/models.py`) is the authority, and
/// Settings prefers the sizes it advertises in `status.models`. Sizes are
/// decimal GB of download, the registry's unit.
struct CleanupModel: Identifiable, Equatable {
    let id: String
    let displayName: String
    let size: String
    let detail: String

    /// LFM3 Q4_K_M on the native runtime: the default on every Mac, 8 GB
    /// ones included. Selected with `set_model` like any writing model.
    static let recommendedFastID = "velora/lfm3-q4_k_m"
    static let maxAccuracy8BitID = "mlx-community/Qwen3.5-4B-MLX-8bit"
    static let maxAccuracy4BitID = "mlx-community/Qwen3.5-4B-MLX-4bit"
    /// Max Accuracy runs the 8-bit 4B from this much RAM, the 4-bit below.
    static let maxAccuracy8BitMinimumRAMGB: Double = 24

    static let all: [CleanupModel] = [
        CleanupModel(
            id: recommendedFastID, displayName: "LFM3 Fast", size: "1.1 GB",
            detail: "About 60 ms. Covers 90% of dictation, live cleanup, and Action Mode."),
        CleanupModel(
            id: maxAccuracy8BitID, displayName: "Qwen 4B Max Accuracy", size: "5.2 GB",
            detail: "About 3× slower. Stronger on heavy prose edits and dense meetings. Uses more memory."),
        CleanupModel(
            id: maxAccuracy4BitID, displayName: "Qwen 4B Max Accuracy", size: "3.1 GB",
            detail: "About 3× slower. Stronger on heavy prose edits and dense meetings. Uses more memory."),
    ]

    static func recommendedMaxAccuracyID(ramGB: Double) -> String {
        ramGB >= maxAccuracy8BitMinimumRAMGB ? maxAccuracy8BitID : maxAccuracy4BitID
    }

    static func catalog(_ id: String) -> CleanupModel? {
        all.first { $0.id == id }
    }
}

/// The one Smart Writing question onboarding and Settings › Models ask.
/// Stored as the existing `cleanup_enabled` preference plus the engine's
/// `cleanup_model`; there is no third key to drift.
enum SmartWritingChoice: String, CaseIterable, Identifiable {
    case fast, maxAccuracy, off

    var id: String { rawValue }

    /// The writing model this answer selects; nil for Off.
    func cleanupModelID(ramGB: Double) -> String? {
        switch self {
        case .fast: return CleanupModel.recommendedFastID
        case .maxAccuracy: return CleanupModel.recommendedMaxAccuracyID(ramGB: ramGB)
        case .off: return nil
        }
    }

    /// Classifies saved state. No model yet means the default, LFM3 Fast;
    /// any standard writing model reads as Max Accuracy.
    init(cleanupEnabled: Bool, cleanupModel: String?) {
        guard cleanupEnabled else {
            self = .off
            return
        }
        let model = cleanupModel ?? ""
        self = model.isEmpty || model == CleanupModel.recommendedFastID
            ? .fast : .maxAccuracy
    }
}

/// Central app configuration.
///
/// Backing store is the versioned `~/.velora/settings.json`. Existing
/// `UserDefaults` values are migrated when that file is first created. The
/// subset the engine needs (model choice, language, cleanup options) is mirrored
/// to `~/.velora/config.json`, followed by a `reload_config` push from callers.
final class AppConfig {
    static let shared: AppConfig = {
        let config = AppConfig(
            defaults: sharedDefaults,
            settingsFileURL: settingsFileURL,
            engineConfigURL: configFileURL)
        L10n.setLanguage(config.interfaceLanguage)
        return config
    }()

    /// `.standard`, or the harness's scratch suite: in any debug build, and in
    /// a local release only under `--selftest` or `--sandbox-e2e`, so a
    /// variable leaking from a shell never redirects a normal release launch.
    private static var sharedDefaults: UserDefaults {
        #if !DEBUG
        var isHarness = CommandLine.arguments.contains("--selftest")
        #if !VELORA_DISTRIBUTION
        isHarness = isHarness || CommandLine.arguments.contains("--sandbox-e2e")
        #endif
        guard isHarness else { return .standard }
        #endif

        if let suite = ProcessInfo.processInfo.environment[scratchDefaultsKey]
            .flatMap(UserDefaults.init(suiteName:)) {
            return suite
        }
        return .standard
    }

    /// Names an absolute-path defaults suite that replaces `.standard` for a
    /// harness (`--window-snapshot`, `--snapshot`, `--selftest`). The bare
    /// binary embeds the app's Info.plist, so its `.standard` IS the
    /// installed app's domain. Release builds read it under `--selftest` only.
    static let scratchDefaultsKey = "VELORA_SCRATCH_DEFAULTS"

    struct ManualDictionarySnapshot: Codable, Equatable {
        var vocabulary: [String]
        var replacements: [String: String]
        /// Mode-scoped words and rules, keyed by the lowercased mode name
        /// (the engine's `mode_vocabulary` / `mode_replacements`).
        var modeVocabulary: [String: [String]] = [:]
        var modeReplacements: [String: [String: String]] = [:]
    }

    private let defaults: UserDefaults
    private let settingsStorageURL: URL
    private let engineConfigStorageURL: URL
    /// Serializes multi-file imports with ordinary preference mutations.
    private let settingsMutationLock = NSLock()
    private let settingsLock = NSLock()
    private var settingsDocument = SettingsDocument.defaults
    private var localSettings = SettingsDocument.MachineLocalSettings.defaults
    private var settingsWriteBlockError: SettingsDocumentError?
    /// Existing or imported speech choices outrank a new machine\'s setup
    /// default. Captured before migration creates the first settings file.
    private(set) var preservesSetupModelChoice: Bool = false
    private static let engineConfigLock = NSLock()

    /// `~/.velora` (or `~/.velora-dev` in `Velora Dev.app`) — shared home for
    /// socket, config, modes, history.
    static var veloraDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            AppIdentity.dataDirectoryName(bundleIdentifier: Bundle.main.bundleIdentifier),
            isDirectory: true)
    }

    static var socketPath: String {
        veloraDirectory.appendingPathComponent("engine.sock").path
    }

    /// App-owned CLI/MCP broker, distinct from the engine's single-owner socket.
    static var controlSocketPath: String {
        veloraDirectory.appendingPathComponent("control.sock").path
    }

    static var configFileURL: URL {
        veloraDirectory.appendingPathComponent("config.json")
    }

    /// Typed portable preferences. This file is safe to copy between Macs as-is.
    static var settingsFileURL: URL {
        veloraDirectory.appendingPathComponent("settings.json")
    }

    static var historyDatabaseURL: URL {
        veloraDirectory.appendingPathComponent("history.sqlite3")
    }

    /// Bounded local execution ledger for Agent Mode. Kept separate from
    /// dictation history so task receipts can be pruned and migrated without
    /// putting the latency-sensitive history store on the same write path.
    static var agentDatabaseURL: URL {
        veloraDirectory.appendingPathComponent("agent.sqlite3")
    }

    /// Independent meeting transcript index and disk-spooled audio root.
    static var meetingsDirectory: URL {
        veloraDirectory.appendingPathComponent("meetings", isDirectory: true)
    }

    static var meetingsDatabaseURL: URL {
        meetingsDirectory.appendingPathComponent("meetings.sqlite3")
    }

    /// `~/.velora/modes` — one JSON file per mode (engine + editor shared).
    static var modesDirectory: URL {
        veloraDirectory.appendingPathComponent("modes", isDirectory: true)
    }

    /// `~/.velora/audio` — archived dictation clips for History → Reprocess.
    static var audioDirectory: URL {
        veloraDirectory.appendingPathComponent("audio", isDirectory: true)
    }

    /// Container extensions the engine may write into the archive: Ogg Opus
    /// today, FLAC and WAV from earlier releases. Old clips must stay legible.
    static let archivedAudioExtensions: Set<String> = ["ogg", "flac", "wav"]

    /// Resolves only engine-owned archive basenames. History is a local file,
    /// but a corrupted or manually edited row must never turn playback,
    /// reprocessing, or deletion into a path traversal outside the archive.
    static func archivedAudioURL(name: String?) -> URL? {
        guard let name, !name.isEmpty,
              name == URL(fileURLWithPath: name).lastPathComponent,
              name.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics
                      .union(CharacterSet(charactersIn: "._-"))
                      .contains($0)
              }),
              archivedAudioExtensions.contains(URL(fileURLWithPath: name).pathExtension)
        else { return nil }
        let root = audioDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(name)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(root.path + "/") else { return nil }
        return candidate
    }

    private enum Key {
        static let onboardingComplete = "velora.onboardingComplete"
        static let modelUpgradePromptSeen = "velora.modelUpgradePromptSeenMilestone"
        /// Legacy P0 curated-picker value (`HotkeyChoice` raw string).
        static let legacyHotkey = "velora.hotkey"
        /// Recorder-era hotkey (`Hotkey.defaultsRepresentation` dictionary).
        static let hotkey = "velora.hotkey.v2"
        static let hotkeyMode = "velora.hotkeyMode"
        static let soundsEnabled = "velora.soundsEnabled"
        static let soundVolume = "velora.soundVolume"
        static let hudPosition = "velora.hudPosition"
        static let hudCustomOriginX = "velora.hudCustomOriginX"
        static let hudCustomOriginY = "velora.hudCustomOriginY"
        static let hudCustomEdge = "velora.hudCustomEdge"
        static let hudAlwaysVisible = "velora.hudAlwaysVisible"
        static let hudVisible = "velora.hudVisible"
        static let appearance = "velora.appearance"
        static let language = "velora.language"
        static let autoPunctuation = "velora.autoPunctuation"
        static let sttModel = "velora.sttModel"
        static let saveAudio = "velora.saveAudio"
        static let romanizeOutput = "velora.romanizeOutput"
        static let learnFromEdits = "velora.learnFromEdits"
        static let vocabMining = "velora.vocabMining"
        static let smartTerminal = "velora.smartTerminal"
        static let voiceCommands = "velora.voiceCommands"
        static let typingFallbackApps = "velora.typingFallbackApps"
        static let typingWPM = "velora.typingWPM"
        static let localAgentAccess = "velora.localAgentAccess"
        static let meetingSuggestions = "velora.meetingSuggestions"
        static let meetingCalendar = "velora.meetingCalendar"
        static let meetingAudioRetentionDays = "velora.meetingAudioRetentionDays"
        static let meetingDiarization = "velora.meetingDiarization"
        static let inputDeviceUID = "velora.inputDeviceUID"
        static let inputDeviceLastUID = "velora.inputDeviceLastUID"
        static let inputDeviceRecentUIDs = "velora.inputDeviceRecentUIDs"
        static let excludedInputDeviceUIDs = "velora.excludedInputDeviceUIDs"
        static let editHotkey = "velora.editHotkey.v1"
        static let voiceEdit = "velora.voiceEdit"
        static let updateChecks = "velora.updateChecks"
        static let autoInstallUpdates = "velora.autoInstallUpdates"
        static let lastUpdateCheckAt = "velora.lastUpdateCheckAt"
        static let skippedUpdateVersion = "velora.skippedUpdateVersion"
        static let deferredUpdateVersion = "velora.deferredUpdateVersion"
        static let deferredUpdateUntil = "velora.deferredUpdateUntil"
        static let cachedReleaseVersion = "velora.cachedReleaseVersion"
        static let cachedReleasePage = "velora.cachedReleasePage"
        static let cachedReleaseNotes = "velora.cachedReleaseNotes"
        static let cachedReleasePublishedAt = "velora.cachedReleasePublishedAt"
        static let cachedReleaseAssetName = "velora.cachedReleaseAssetName"
        static let cachedReleaseAssetURL = "velora.cachedReleaseAssetURL"
        static let cachedReleaseAssetSize = "velora.cachedReleaseAssetSize"
        static let launchAtLogin = "velora.launchAtLogin"
    }

    /// Injected URLs keep migration and rollback tests out of the developer's
    /// real ~/.velora directory.
    init(
        defaults: UserDefaults,
        settingsFileURL: URL,
        engineConfigURL: URL,
        registerDefaults: Bool = true
    ) {
        self.defaults = defaults
        settingsStorageURL = settingsFileURL
        engineConfigStorageURL = engineConfigURL
        let existingEngine = (try? Data(contentsOf: engineConfigURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        // Registered defaults are process-wide, so a later AppConfig (the
        // selftest's) would read the shared one's registered speech model
        // as a choice. Only a stored value counts.
        let storedSpeech = defaults.object(forKey: Key.sttModel) as? String
        let registeredSpeech = defaults.volatileDomain(
            forName: UserDefaults.registrationDomain)[Key.sttModel] as? String
        preservesSetupModelChoice = FileManager.default.fileExists(atPath: settingsFileURL.path)
            || (existingEngine?["stt_model"] as? String)?.isEmpty == false
            || (storedSpeech?.isEmpty == false && storedSpeech != registeredSpeech)
        if registerDefaults {
            defaults.register(defaults: [
                Key.hotkeyMode: HotkeyMode.hold.rawValue,
                Key.soundsEnabled: true,
                Key.soundVolume: 40.0,
                // Bottom-right by default: bottom-center is where Wispr Flow (and
                // Superwhisper) park their pills, and the persistent idle pill must
                // never fight another dictation HUD for the same pixels.
                Key.hudPosition: HUDPosition.bottomRight.rawValue,
                Key.hudAlwaysVisible: true,
                Key.hudVisible: true,
                Key.appearance: "system",
                Key.language: "auto",
                Key.autoPunctuation: true,
                Key.sttModel: STTModel.defaultID,
                Key.saveAudio: true,
                Key.romanizeOutput: false,
                Key.learnFromEdits: true,
                Key.vocabMining: true,
                Key.smartTerminal: true,
                Key.voiceCommands: true,
                Key.typingWPM: 40,
                Key.localAgentAccess: false,
                Key.meetingSuggestions: true,
                Key.meetingCalendar: false,
                Key.meetingAudioRetentionDays: 30,
                Key.meetingDiarization: true,
                Key.voiceEdit: true,
                Key.updateChecks: true,
                Key.launchAtLogin: false,
                // Off by default: downloading and swapping the app without being
                // asked should be something the user opted into.
                Key.autoInstallUpdates: false,
            ])
        }
        localSettings = Self.migratedLocalSettings(defaults: defaults)
        loadOrMigrateSettings()
        dropRetiredSpeechModels()
    }

    /// Persist once what the getters already resolve, so the stored settings
    /// stop carrying a speech model the app no longer offers. A keyboard
    /// route on one follows the selected model.
    private func dropRetiredSpeechModels() {
        let selected = sttModel
        updateSettings { settings in
            if STTModel.retired.contains(settings.models.speech) {
                settings.models.speech = selected
            }
            for (source, route) in settings.models.keyboardRoutes where STTModel.retired.contains(route.model) {
                settings.models.keyboardRoutes[source]?.model = selected
            }
        }
    }

    private func loadOrMigrateSettings() {
        let fileExists = FileManager.default.fileExists(atPath: settingsStorageURL.path)
        if fileExists {
            do {
                let data = try Data(contentsOf: settingsStorageURL)
                let sourceVersion = try SettingsDocumentCodec.sourceVersion(data)
                let loaded = try SettingsDocumentCodec.decode(data)
                settingsDocument = loaded
                if sourceVersion < SettingsDocument.currentVersion {
                    do {
                        try persistSettingsDocument(loaded)
                        NSLog(
                            "Velora: migrated settings.json from version %ld to version %ld",
                            sourceVersion, SettingsDocument.currentVersion)
                    } catch {
                        settingsWriteBlockError = .couldNotSave
                        NSLog("Velora: migrated settings in memory but could not persist them: \(error)")
                    }
                }
                return
            } catch let error as SettingsDocumentError {
                if case .unsupportedVersion = error {
                    settingsWriteBlockError = error
                    settingsDocument = Self.migratedSettingsDocument(
                        defaults: defaults, engineConfigURL: engineConfigStorageURL)
                    NSLog("Velora: settings.json is from a newer app version; leaving it untouched")
                    return
                }
                guard preserveCorruptSettingsFile() else {
                    settingsWriteBlockError = .couldNotSave
                    settingsDocument = Self.migratedSettingsDocument(
                        defaults: defaults, engineConfigURL: engineConfigStorageURL)
                    return
                }
                NSLog("Velora: settings.json was invalid and was preserved: \(error)")
            } catch {
                guard preserveCorruptSettingsFile() else {
                    settingsWriteBlockError = .couldNotSave
                    settingsDocument = Self.migratedSettingsDocument(
                        defaults: defaults, engineConfigURL: engineConfigStorageURL)
                    return
                }
                NSLog("Velora: settings.json was invalid and was preserved: \(error)")
            }
        }

        // Once portable settings exist, UserDefaults are only historical
        // migration input. Recover a missing/corrupt canonical file from the
        // app-owned last-known-good copy instead of silently resurrecting
        // stale pre-migration preferences.
        if let recovered = recoverSettingsBackup() {
            settingsDocument = recovered
            do {
                try persistSettingsDocument(recovered)
                NSLog("Velora: recovered settings.json from its last-known-good copy")
            } catch {
                settingsWriteBlockError = .couldNotSave
                NSLog("Velora: recovered settings in memory but could not restore settings.json: \(error)")
            }
            return
        }

        settingsDocument = Self.migratedSettingsDocument(
            defaults: defaults, engineConfigURL: engineConfigStorageURL)
        do {
            try persistSettingsDocument(settingsDocument)
        } catch {
            settingsWriteBlockError = .couldNotSave
            NSLog("Velora: failed to create settings.json: \(error)")
        }
    }

    /// One-time bridge from the previous UserDefaults-backed implementation.
    /// Registered defaults make missing keys resolve to the same values a fresh
    /// install used before settings.json existed.
    static func migratedSettingsDocument(
        defaults: UserDefaults,
        engineConfigURL: URL
    ) -> SettingsDocument {
        let defaultDocument = SettingsDocument.defaults
        var document = defaultDocument

        let storedHotkey: Hotkey = {
            if let dict = defaults.dictionary(forKey: Key.hotkey),
               let value = Hotkey(defaultsRepresentation: dict), value.isValidSettingsHotkey {
                return value
            }
            if let legacy = defaults.string(forKey: Key.legacyHotkey),
               let value = Hotkey(legacyChoice: legacy) {
                return value
            }
            return defaultDocument.settings.shortcuts.dictation
        }()
        let storedEditHotkey: Hotkey = {
            guard let dict = defaults.dictionary(forKey: Key.editHotkey),
                  let value = Hotkey(defaultsRepresentation: dict),
                  value.isValidSettingsHotkey,
                  value != storedHotkey else {
                let preferred = defaultDocument.settings.shortcuts.editSelection
                return preferred != storedHotkey
                    ? preferred
                    : defaultDocument.settings.shortcuts.dictation
            }
            return value
        }()

        let appearance = defaults.string(forKey: Key.appearance) ?? "system"
        document.settings.general.appearance = ["system", "light", "dark"].contains(appearance)
            ? appearance : "system"
        let volume = defaults.double(forKey: Key.soundVolume)
        document.settings.general.soundsEnabled = defaults.bool(forKey: Key.soundsEnabled)
        document.settings.general.soundVolume = volume.isFinite ? min(100, max(0, volume)) : 40

        document.settings.hud.position = HUDPosition(
            rawValue: defaults.string(forKey: Key.hudPosition) ?? "") ?? .bottomRight
        if defaults.object(forKey: Key.hudCustomOriginX) != nil {
            let x = defaults.double(forKey: Key.hudCustomOriginX)
            let y = defaults.double(forKey: Key.hudCustomOriginY)
            if x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) {
                document.settings.hud.customOrigin = .init(x: x, y: y)
            }
        }
        document.settings.hud.customEdge = HUDEdge(
            rawValue: defaults.string(forKey: Key.hudCustomEdge) ?? "") ?? .center
        document.settings.hud.alwaysVisible = defaults.bool(forKey: Key.hudAlwaysVisible)
        document.settings.hud.visible = defaults.bool(forKey: Key.hudVisible)

        let language = defaults.string(forKey: Key.language) ?? "auto"
        document.settings.dictation.language = !language.isEmpty
            && language.count <= 32
            && language.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
            }
            ? language : "auto"
        document.settings.dictation.autoPunctuation = defaults.bool(forKey: Key.autoPunctuation)
        document.settings.dictation.saveAudio = defaults.bool(forKey: Key.saveAudio)
        document.settings.dictation.romanizeOutput = defaults.bool(forKey: Key.romanizeOutput)
        document.settings.dictation.learnFromEdits = defaults.bool(forKey: Key.learnFromEdits)
        document.settings.dictation.vocabularyMining = defaults.bool(forKey: Key.vocabMining)
        document.settings.dictation.smartTerminal = defaults.bool(forKey: Key.smartTerminal)
        document.settings.dictation.voiceCommands = defaults.bool(forKey: Key.voiceCommands)
        let fallbackApps = defaults.stringArray(forKey: Key.typingFallbackApps)
            ?? Self.defaultTypingFallbackApps
        document.settings.dictation.typingFallbackApps = Array(fallbackApps.prefix(256)).filter {
            !$0.isEmpty && $0.count <= 512
                && $0.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0)
                }
        }
        document.settings.dictation.typingWordsPerMinute =
            max(1, defaults.integer(forKey: Key.typingWPM))

        let speechModel = defaults.string(forKey: Key.sttModel) ?? STTModel.defaultID
        document.settings.models.speech = speechModel.isEmpty || speechModel.count > 512
            || speechModel.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) ? STTModel.defaultID : speechModel
        if let data = try? Data(contentsOf: engineConfigURL),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let enabled = payload["cleanup_enabled"] as? Bool {
                document.settings.engine.cleanupEnabled = enabled
            }
            if let mode = payload["default_mode"] as? String,
               !mode.isEmpty, mode.count <= 128,
               mode.unicodeScalars.allSatisfy({
                   !CharacterSet.controlCharacters.contains($0)
               }) {
                document.settings.engine.defaultMode = mode
            }
            if let streaming = payload["streaming_cleanup"] as? Bool {
                document.settings.engine.streamingCleanup = streaming
            }
            if let seconds = (payload["max_recording_s"] as? NSNumber)?.doubleValue,
               seconds.isFinite, seconds > 0, seconds <= 86_400 {
                document.settings.engine.maximumRecordingSeconds =
                    seconds == SettingsDocument.Engine.legacyMaximumRecordingSeconds
                    ? SettingsDocument.Engine.defaultMaximumRecordingSeconds
                    : seconds
            }
            if let days = (payload["audio_retention_days"] as? NSNumber)?.doubleValue,
               days.isFinite, days > 0, days <= 36_500 {
                document.settings.engine.audioRetentionDays = days
            }
            if let megabytes = (payload["audio_max_mb"] as? NSNumber)?.doubleValue,
               megabytes.isFinite, megabytes >= 0, megabytes <= 1_048_576 {
                document.settings.engine.audioMaximumMegabytes = megabytes
            }
        }

        document.settings.meetings.suggestions = defaults.bool(forKey: Key.meetingSuggestions)
        document.settings.meetings.audioRetentionDays =
            min(365, max(1, defaults.integer(forKey: Key.meetingAudioRetentionDays)))
        document.settings.meetings.diarization = defaults.bool(forKey: Key.meetingDiarization)
        let migratedAction = SettingsDocument.Shortcuts.defaultActionHotkey
        let migratedStream = SettingsDocument.Shortcuts.defaultStreamHotkey(
            excluding: [storedHotkey, storedEditHotkey, migratedAction])
        let migratedProofread = SettingsDocument.Shortcuts.defaultProofreadHotkey(
            excluding: [storedHotkey, storedEditHotkey,
                        migratedStream, migratedAction])
        let migratedDictateAndSend = SettingsDocument.Shortcuts.defaultDictateAndSendHotkey(
            excluding: [storedHotkey, storedEditHotkey,
                        migratedStream, migratedProofread, migratedAction])
        document.settings.shortcuts = .init(
            dictation: storedHotkey,
            editSelection: storedEditHotkey,
            voiceEdit: defaults.bool(forKey: Key.voiceEdit),
            proofreadSelection: migratedProofread,
            proofreadEnabled: true,
            streamTyping: migratedStream,
            streamTypingEnabled: true,
            behavior: HotkeyMode(
                rawValue: defaults.string(forKey: Key.hotkeyMode) ?? "") ?? .hold,
            action: migratedAction,
            actionsEnabled: true,
            backgroundActions: true,
            dictateAndSend: migratedDictateAndSend,
            dictateAndSendEnabled: true)
        document.settings.updates = .init(
            checkAutomatically: defaults.bool(forKey: Key.updateChecks),
            installAutomatically: defaults.bool(forKey: Key.autoInstallUpdates))

        return document
    }

    /// Machine identity, security gates, and OS-backed choices deliberately
    /// stay outside the portable JSON document.
    static func migratedLocalSettings(
        defaults: UserDefaults
    ) -> SettingsDocument.MachineLocalSettings {
        func validUpdateVersion(_ raw: String?) -> String? {
            guard let raw, !raw.isEmpty, raw.count <= 64,
                  raw.range(
                    of: "^[0-9A-Za-z.-]+$", options: .regularExpression) != nil
            else { return nil }
            return raw
        }
        func validUID(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 1_024,
                  value.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0)
                  })
            else { return nil }
            return value
        }
        func validUIDList(_ raw: [String]?, limit: Int) -> [String] {
            var seen: Set<String> = []
            var list: [String] = []
            for candidate in raw ?? [] {
                guard let uid = validUID(candidate), !seen.contains(uid) else { continue }
                seen.insert(uid)
                list.append(uid)
                if list.count == limit { break }
            }
            return list
        }
        let validInputDevice = validUID(defaults.string(forKey: Key.inputDeviceUID))
        let inputDeviceLast = validUID(defaults.string(forKey: Key.inputDeviceLastUID))
        let inputDeviceRecent = validUIDList(
            defaults.stringArray(forKey: Key.inputDeviceRecentUIDs),
            limit: MicrophoneSelection.recentLimit)
        let excludedInputDevices = validUIDList(
            defaults.stringArray(forKey: Key.excludedInputDeviceUIDs), limit: 64)
        let lastUpdateCheck = defaults.double(forKey: Key.lastUpdateCheckAt)
        let deferredUpdateUntil = defaults.double(forKey: Key.deferredUpdateUntil)
        let cachedReleasePage = defaults.string(forKey: Key.cachedReleasePage)
            .flatMap { value in
                !value.isEmpty && value.count <= 2_048
                    && value.unicodeScalars.allSatisfy {
                        !CharacterSet.controlCharacters.contains($0)
                    } ? value : nil
            }
        let cachedReleaseNotes = defaults.string(forKey: Key.cachedReleaseNotes)
            .flatMap { value in
                !value.isEmpty && value.utf8.count <= 524_288 ? value : nil
            }
        let cachedReleasePublishedAt =
            defaults.double(forKey: Key.cachedReleasePublishedAt)
        let cachedReleaseAssetName = defaults.string(
            forKey: Key.cachedReleaseAssetName
        ).flatMap { value in
            !value.isEmpty && value.count <= 255 && value.hasSuffix(".dmg")
                && !value.contains("/") && !value.contains("\\")
                && value.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0)
                } ? value : nil
        }
        let cachedReleaseAssetURL = defaults.string(
            forKey: Key.cachedReleaseAssetURL
        ).flatMap { value in
            !value.isEmpty && value.count <= 2_048
                && value.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0)
                } ? value : nil
        }
        let cachedReleaseAssetSize = defaults.integer(
            forKey: Key.cachedReleaseAssetSize)
        return .init(
            onboardingComplete: defaults.bool(forKey: Key.onboardingComplete),
            inputDeviceUid: validInputDevice,
            inputDeviceLastUid: inputDeviceLast,
            inputDeviceRecentUids: inputDeviceRecent,
            excludedInputDeviceUids: excludedInputDevices,
            localAgentAccess: defaults.bool(forKey: Key.localAgentAccess),
            meetingCalendar: defaults.bool(forKey: Key.meetingCalendar),
            launchAtLogin: defaults.bool(forKey: Key.launchAtLogin),
            lastUpdateCheck: lastUpdateCheck.isFinite ? max(0, lastUpdateCheck) : 0,
            skippedUpdateVersion: validUpdateVersion(
                defaults.string(forKey: Key.skippedUpdateVersion)),
            deferredUpdateVersion: validUpdateVersion(
                defaults.string(forKey: Key.deferredUpdateVersion)),
            deferredUpdateUntil: deferredUpdateUntil.isFinite
                ? max(0, deferredUpdateUntil) : 0,
            cachedReleaseVersion: validUpdateVersion(
                defaults.string(forKey: Key.cachedReleaseVersion)),
            cachedReleasePage: cachedReleasePage,
            cachedReleaseNotes: cachedReleaseNotes,
            cachedReleasePublishedAt: cachedReleasePublishedAt.isFinite
                ? max(0, cachedReleasePublishedAt) : 0,
            cachedReleaseAssetName: cachedReleaseAssetName,
            cachedReleaseAssetURL: cachedReleaseAssetURL,
            cachedReleaseAssetSize: max(0, cachedReleaseAssetSize))
    }

    @discardableResult
    private func preserveCorruptSettingsFile() -> Bool {
        let backup = settingsStorageURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: settingsStorageURL, to: backup)
            return true
        } catch {
            NSLog("Velora: failed to preserve corrupt settings.json: \(error)")
            return false
        }
    }

    private var settingsBackupURL: URL {
        settingsStorageURL.deletingPathExtension()
            .appendingPathExtension("backup.json")
    }

    private func recoverSettingsBackup() -> SettingsDocument? {
        guard let data = try? Data(contentsOf: settingsBackupURL),
              let recovered = try? SettingsDocumentCodec.decode(data) else { return nil }
        return recovered
    }

    private func writeSettingsBackup(_ data: Data) {
        do {
            try data.write(to: settingsBackupURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: settingsBackupURL.path)
        } catch {
            NSLog("Velora: could not refresh settings backup: \(error)")
        }
    }

    private func persistSettingsDocument(_ document: SettingsDocument) throws {
        try SettingsDocumentCodec.validate(document)
        let data = try SettingsDocumentCodec.encode(document)
        do {
            try FileManager.default.createDirectory(
                at: settingsStorageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try data.write(to: settingsStorageURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: settingsStorageURL.path)
            writeSettingsBackup(data)
        } catch {
            throw SettingsDocumentError.couldNotSave
        }
    }

    private func readSetting<Value>(
        _ keyPath: KeyPath<SettingsDocument.PortableSettings, Value>
    ) -> Value {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        return settingsDocument.settings[keyPath: keyPath]
    }

    private func readLocalSetting<Value>(
        _ keyPath: KeyPath<SettingsDocument.MachineLocalSettings, Value>
    ) -> Value {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        return localSettings[keyPath: keyPath]
    }

    private func updateSettings(
        _ mutation: (inout SettingsDocument.PortableSettings) -> Void
    ) {
        settingsMutationLock.lock()
        defer { settingsMutationLock.unlock() }
        settingsLock.lock()
        defer { settingsLock.unlock() }
        guard settingsWriteBlockError == nil else {
            NSLog("Velora: settings change ignored because settings.json is write-protected")
            return
        }
        var candidate = settingsDocument
        mutation(&candidate.settings)
        guard candidate != settingsDocument else { return }
        do {
            try persistSettingsDocument(candidate)
            settingsDocument = candidate
        } catch {
            NSLog("Velora: failed to persist settings change: \(error)")
        }
    }

    private func updateLocalSettings(
        _ mutation: (inout SettingsDocument.MachineLocalSettings) -> Void
    ) {
        settingsMutationLock.lock()
        defer { settingsMutationLock.unlock() }
        settingsLock.lock()
        defer { settingsLock.unlock() }
        var candidate = localSettings
        mutation(&candidate)
        guard candidate != localSettings else { return }
        localSettings = candidate
        persistLocalSettings(candidate)
    }

    private func persistLocalSettings(_ local: SettingsDocument.MachineLocalSettings) {
        defaults.set(local.onboardingComplete, forKey: Key.onboardingComplete)
        if let uid = local.inputDeviceUid {
            defaults.set(uid, forKey: Key.inputDeviceUID)
        } else {
            defaults.removeObject(forKey: Key.inputDeviceUID)
        }
        if let last = local.inputDeviceLastUid {
            defaults.set(last, forKey: Key.inputDeviceLastUID)
        } else {
            defaults.removeObject(forKey: Key.inputDeviceLastUID)
        }
        if local.inputDeviceRecentUids.isEmpty {
            defaults.removeObject(forKey: Key.inputDeviceRecentUIDs)
        } else {
            defaults.set(local.inputDeviceRecentUids, forKey: Key.inputDeviceRecentUIDs)
        }
        if local.excludedInputDeviceUids.isEmpty {
            defaults.removeObject(forKey: Key.excludedInputDeviceUIDs)
        } else {
            defaults.set(local.excludedInputDeviceUids, forKey: Key.excludedInputDeviceUIDs)
        }
        defaults.set(local.localAgentAccess, forKey: Key.localAgentAccess)
        defaults.set(local.meetingCalendar, forKey: Key.meetingCalendar)
        defaults.set(local.launchAtLogin, forKey: Key.launchAtLogin)
        defaults.set(local.lastUpdateCheck, forKey: Key.lastUpdateCheckAt)
        if let version = local.skippedUpdateVersion {
            defaults.set(version, forKey: Key.skippedUpdateVersion)
        } else {
            defaults.removeObject(forKey: Key.skippedUpdateVersion)
        }
        if let version = local.deferredUpdateVersion {
            defaults.set(version, forKey: Key.deferredUpdateVersion)
        } else {
            defaults.removeObject(forKey: Key.deferredUpdateVersion)
        }
        defaults.set(local.deferredUpdateUntil, forKey: Key.deferredUpdateUntil)
        if let version = local.cachedReleaseVersion {
            defaults.set(version, forKey: Key.cachedReleaseVersion)
        } else {
            defaults.removeObject(forKey: Key.cachedReleaseVersion)
        }
        if let page = local.cachedReleasePage {
            defaults.set(page, forKey: Key.cachedReleasePage)
        } else {
            defaults.removeObject(forKey: Key.cachedReleasePage)
        }
        if let notes = local.cachedReleaseNotes {
            defaults.set(notes, forKey: Key.cachedReleaseNotes)
        } else {
            defaults.removeObject(forKey: Key.cachedReleaseNotes)
        }
        defaults.set(
            local.cachedReleasePublishedAt, forKey: Key.cachedReleasePublishedAt)
        if let name = local.cachedReleaseAssetName {
            defaults.set(name, forKey: Key.cachedReleaseAssetName)
        } else {
            defaults.removeObject(forKey: Key.cachedReleaseAssetName)
        }
        if let url = local.cachedReleaseAssetURL {
            defaults.set(url, forKey: Key.cachedReleaseAssetURL)
        } else {
            defaults.removeObject(forKey: Key.cachedReleaseAssetURL)
        }
        defaults.set(local.cachedReleaseAssetSize, forKey: Key.cachedReleaseAssetSize)
    }

    // MARK: - App-side preferences

    var onboardingComplete: Bool {
        get { readLocalSetting(\.onboardingComplete) }
        set { updateLocalSettings { $0.onboardingComplete = newValue } }
    }

    /// The newest "faster models are ready" announcement this Mac has
    /// answered (`ModelUpgradePromptPolicy.milestone`). Machine-local on
    /// purpose: each Mac has its own downloads to decide about.
    var modelUpgradePromptSeenMilestone: String? {
        get { defaults.string(forKey: Key.modelUpgradePromptSeen) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.modelUpgradePromptSeen)
            } else {
                defaults.removeObject(forKey: Key.modelUpgradePromptSeen)
            }
        }
    }

    /// The dictation hotkey (recorder format; default Right Option).
    var hotkey: Hotkey {
        get { readSetting(\.shortcuts.dictation) }
        set { updateSettings { $0.shortcuts.dictation = newValue } }
    }

    /// Safe Voice Edit: select text, press this, speak an instruction.
    var editHotkey: Hotkey {
        get { readSetting(\.shortcuts.editSelection) }
        set { updateSettings { $0.shortcuts.editSelection = newValue } }
    }

    var voiceEdit: Bool {
        get { readSetting(\.shortcuts.voiceEdit) }
        set { updateSettings { $0.shortcuts.voiceEdit = newValue } }
    }

    /// What the monitor should listen for — nil when the feature is off.
    var activeEditHotkey: Hotkey? { voiceEdit ? editHotkey : nil }

    /// Fix spelling and grammar in the exact selected range, without speech.
    var proofreadHotkey: Hotkey {
        get { readSetting(\.shortcuts.proofreadSelection) }
        set { updateSettings { $0.shortcuts.proofreadSelection = newValue } }
    }

    var proofreadEnabled: Bool {
        get { readSetting(\.shortcuts.proofreadEnabled) }
        set { updateSettings { $0.shortcuts.proofreadEnabled = newValue } }
    }

    var activeProofreadHotkey: Hotkey? {
        proofreadEnabled ? proofreadHotkey : nil
    }

    /// Stream Typing: hold this to see provisional speech at the cursor.
    var streamTypingHotkey: Hotkey {
        get { readSetting(\.shortcuts.streamTyping) }
        set { updateSettings { $0.shortcuts.streamTyping = newValue } }
    }

    var streamTypingEnabled: Bool {
        get { readSetting(\.shortcuts.streamTypingEnabled) }
        set { updateSettings { $0.shortcuts.streamTypingEnabled = newValue } }
    }

    var activeStreamTypingHotkey: Hotkey? {
        streamTypingEnabled ? streamTypingHotkey : nil
    }

    /// Action Mode: hold this, speak a command, Velora carries it out.
    var actionHotkey: Hotkey {
        get { readSetting(\.shortcuts.action) }
        set { updateSettings { $0.shortcuts.action = newValue } }
    }

    var actionsEnabled: Bool {
        get { readSetting(\.shortcuts.actionsEnabled) }
        set { updateSettings { $0.shortcuts.actionsEnabled = newValue } }
    }

    /// Actions drive a background window through the user's Cua Driver when
    /// one is installed, leaving the user's cursor and focus alone. A no-op
    /// when the driver is absent.
    var backgroundActions: Bool {
        get { readSetting(\.shortcuts.backgroundActions) }
        set { updateSettings { $0.shortcuts.backgroundActions = newValue } }
    }

    var actionShellAccess: Bool {
        get { readSetting(\.shortcuts.actionShellAccess) }
        set { updateSettings { $0.shortcuts.actionShellAccess = newValue } }
    }

    /// The model that plans actions.
    var actionBrain: ActionBrain {
        get { readSetting(\.shortcuts.actionBrain) }
        set { updateSettings { $0.shortcuts.actionBrain = newValue } }
    }

    var activeActionHotkey: Hotkey? { actionsEnabled ? actionHotkey : nil }

    /// Dictate & Send: hold to see live words, release to paste and press Return.
    var dictateAndSendHotkey: Hotkey {
        get { readSetting(\.shortcuts.dictateAndSend) }
        set { updateSettings { $0.shortcuts.dictateAndSend = newValue } }
    }

    var dictateAndSendEnabled: Bool {
        get { readSetting(\.shortcuts.dictateAndSendEnabled) }
        set { updateSettings { $0.shortcuts.dictateAndSendEnabled = newValue } }
    }

    var activeDictateAndSendHotkey: Hotkey? {
        dictateAndSendEnabled ? dictateAndSendHotkey : nil
    }

    /// Pressed during an active dictation to immediately finish, paste, and send.
    var sendWhileRecordingHotkey: Hotkey {
        get { readSetting(\.shortcuts.sendWhileRecording) }
        set { updateSettings { $0.shortcuts.sendWhileRecording = newValue } }
    }

    var sendWhileRecordingEnabled: Bool {
        get { readSetting(\.shortcuts.sendWhileRecordingEnabled) }
        set { updateSettings { $0.shortcuts.sendWhileRecordingEnabled = newValue } }
    }

    var activeSendWhileRecordingHotkey: Hotkey? {
        sendWhileRecordingEnabled ? sendWhileRecordingHotkey : nil
    }

    var autoSendKey: AutoSendKey {
        get { readSetting(\.dictation.autoSendKey) }
        set { updateSettings { $0.dictation.autoSendKey = newValue } }
    }

    var autoSendBlockedApps: [String] {
        get { readSetting(\.dictation.autoSendBlockedApps) }
        set { updateSettings { $0.dictation.autoSendBlockedApps = newValue } }
    }

    /// Email clients where pressing Return/Cmd+Return automatically could send
    /// an unreviewed email. Dictate & Send still pastes a draft safely here.
    static let defaultAutoSendBlockedApps = [
        "com.apple.mail",
        "com.microsoft.Outlook",
        "com.superhuman.Electron",
    ]

    /// Every non-dictation hotkey the monitor should watch, by role.
    ///
    /// A role whose binding collides with dictation or with an earlier role is
    /// dropped rather than registered: the monitor resolves collisions by
    /// first-match, so registering it would leave the user with a shortcut that
    /// silently does something else. An upgrade can create exactly this — a user
    /// who had bound Voice Edit to the new Action default gets both on one chord.
    var activeSecondaryHotkeys: [SecondaryHotkeyRole: Hotkey] {
        var table: [SecondaryHotkeyRole: Hotkey] = [:]
        let dictation = hotkey
        if let edit = activeEditHotkey, edit != dictation { table[.edit] = edit }
        if let proofread = activeProofreadHotkey, proofread != dictation,
           proofread != table[.edit] {
            table[.proofread] = proofread
        }
        if let stream = activeStreamTypingHotkey, stream != dictation,
           stream != table[.edit], stream != table[.proofread] {
            table[.stream] = stream
        }
        if let action = activeActionHotkey, action != dictation,
           action != table[.edit], action != table[.proofread],
           action != table[.stream] {
            table[.action] = action
        }
        if let send = activeDictateAndSendHotkey, send != dictation,
           !table.values.contains(send) {
            table[.dictateAndSend] = send
        }
        if secondDictationEnabled, secondDictationHotkey != dictation,
           !table.values.contains(secondDictationHotkey) {
            table[.alternateDictation] = secondDictationHotkey
        }
        return table
    }

    var secondDictationHotkey: Hotkey {
        get { readSetting(\.shortcuts.secondDictation) }
        set { updateSettings { $0.shortcuts.secondDictation = newValue } }
    }

    @discardableResult
    func restoreDictationShortcutDefaults() throws -> SettingsDocument.Shortcuts {
        settingsMutationLock.lock()
        defer { settingsMutationLock.unlock() }
        settingsLock.lock()
        defer { settingsLock.unlock() }
        if let error = settingsWriteBlockError { throw error }
        guard let restored = settingsDocument.settings.shortcuts.restoringDictationDefaults() else {
            throw SettingsDocumentError.shortcutConflict
        }
        var candidate = settingsDocument
        candidate.settings.shortcuts = restored
        try persistSettingsDocument(candidate)
        settingsDocument = candidate
        return restored
    }
    var secondDictationEnabled: Bool {
        get { readSetting(\.shortcuts.secondDictationEnabled) }
        set { updateSettings { $0.shortcuts.secondDictationEnabled = newValue } }
    }

    var hotkeyMode: HotkeyMode {
        get { readSetting(\.shortcuts.behavior) }
        set { updateSettings { $0.shortcuts.behavior = newValue } }
    }

    var followKeyboardLanguage: Bool {
        get { readSetting(\.models.followKeyboardLanguage) }
        set { updateSettings { $0.models.followKeyboardLanguage = newValue }; writeEngineConfig() }
    }
    var keyboardSpeechRoutes: [String: KeyboardSpeechRoute] {
        get { readSetting(\.models.keyboardRoutes) }
        set { updateSettings { $0.models.keyboardRoutes = newValue }; writeEngineConfig() }
    }
    var cleanupMemoryPolicy: CleanupMemoryPolicy {
        get { readSetting(\.engine.memoryPolicy) }
        set { updateSettings { $0.engine.memoryPolicy = newValue }; writeEngineConfig() }
    }
    var cleanupIdleMinutes: Double {
        get { readSetting(\.engine.cleanupIdleMinutes) }
        set { updateSettings { $0.engine.cleanupIdleMinutes = min(120, max(1, newValue)) }; writeEngineConfig() }
    }

    var dictationDelivery: DictationDelivery {
        get { readSetting(\.dictation.delivery) }
        set { updateSettings { $0.dictation.delivery = newValue } }
    }
    var removeHesitations: Bool {
        get { readSetting(\.dictation.removeHesitations) }
        set { updateSettings { $0.dictation.removeHesitations = newValue }; writeEngineConfig() }
    }
    var showLiveWords: Bool {
        get { readSetting(\.dictation.showLiveWords) }
        set { updateSettings { $0.dictation.showLiveWords = newValue } }
    }

    var soundsEnabled: Bool {
        get { readSetting(\.general.soundsEnabled) }
        set { updateSettings { $0.general.soundsEnabled = newValue } }
    }

    var interfaceLanguage: InterfaceLanguage {
        get { readSetting(\.general.interfaceLanguage) }
        set { updateSettings { $0.general.interfaceLanguage = newValue } }
    }

    var soundSet: SoundSet {
        get { readSetting(\.general.soundSet) }
        set { updateSettings { $0.general.soundSet = newValue } }
    }

    /// 0–100 slider value; playback volume is this / 100.
    var soundVolume: Double {
        get { readSetting(\.general.soundVolume) }
        set { updateSettings { $0.general.soundVolume = min(100, max(0, newValue)) } }
    }

    var hudPosition: HUDPosition {
        get { readSetting(\.hud.position) }
        set { updateSettings { $0.hud.position = newValue } }
    }

    /// Keep the HUD on screen as a small idle pill when nothing is recording.
    /// Clicking the pill starts/stops dictation; right-click opens quick actions.
    var hudAlwaysVisible: Bool {
        get { readSetting(\.hud.alwaysVisible) }
        set { updateSettings { $0.hud.alwaysVisible = newValue } }
    }

    /// "Show pill": false after "Hide Pill" (HUD context menu) or Never in
    /// the General › Show pill picker. While false no HUD state orders the
    /// panel on screen; dictation itself keeps working.
    var hudVisible: Bool {
        get { readSetting(\.hud.visible) }
        set { updateSettings { $0.hud.visible = newValue } }
    }

    /// Growth anchor for the dragged (custom) pill position — chosen from
    /// where the pill was dropped so the capsule always grows toward open
    /// screen space instead of cropping at a screen edge.
    var hudCustomEdge: HUDEdge {
        get { readSetting(\.hud.customEdge) }
        set { updateSettings { $0.hud.customEdge = newValue } }
    }

    /// Persisted custom HUD spot: the standby pill's CENTER as a fraction
    /// (0…1) of the screen's visible frame, so it survives resolution and
    /// monitor changes and always restores on-screen. `nil` until first drag.
    /// See `HUDPanel.customFraction` / `customPillRect`.
    var hudCustomOrigin: CGPoint? {
        get {
            guard let point = readSetting(\.hud.customOrigin) else { return nil }
            return CGPoint(x: point.x, y: point.y)
        }
        set {
            updateSettings { settings in
                settings.hud.customOrigin = newValue.map {
                    .init(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y)))
                }
            }
        }
    }

    /// UID of the microphone to record from; nil = follow the system default.
    /// Kept while the device is unplugged so the choice wins again on
    /// reconnect (see MicrophoneSelection). Every explicit pick also joins the
    /// recent-choice list the resolve ladder falls back to.
    var inputDeviceUID: String? {
        get { readLocalSetting(\.inputDeviceUid) }
        set {
            updateLocalSettings { local in
                local.inputDeviceUid = newValue
                guard let uid = newValue.flatMap(MicrophoneSelection.Ladder.identity)
                else { return }
                local.inputDeviceRecentUids =
                    ([uid] + local.inputDeviceRecentUids.filter { $0 != uid })
                        .prefix(MicrophoneSelection.recentLimit)
                        .map { $0 }
            }
        }
    }

    /// The microphone that actually delivered audio for the last take. Read by
    /// the resolve ladder only when the chosen device and the system default
    /// are both unusable.
    var inputDeviceLastUID: String? {
        get { readLocalSetting(\.inputDeviceLastUid) }
        set { updateLocalSettings { $0.inputDeviceLastUid = newValue } }
    }

    /// Microphones the user picked before, most recent first.
    var recentInputDeviceUIDs: [String] {
        readLocalSetting(\.inputDeviceRecentUids)
    }

    /// Microphones the resolve ladder must never select automatically.
    var excludedInputDeviceUIDs: [String] {
        get { readLocalSetting(\.excludedInputDeviceUids) }
        set {
            updateLocalSettings { local in
                var seen: Set<String> = []
                local.excludedInputDeviceUids = newValue
                    .compactMap(MicrophoneSelection.Ladder.identity)
                    .filter { seen.insert($0).inserted }
            }
        }
    }

    /// "system" | "light" | "dark"
    var appearance: String {
        get { readSetting(\.general.appearance) }
        set { updateSettings { $0.general.appearance = newValue } }
    }

    /// Desired launch-at-login state. `SMAppService` remains the runtime
    /// authority; SettingsModel reconciles this value after each system call.
    var launchAtLogin: Bool {
        get { readLocalSetting(\.launchAtLogin) }
        set { updateLocalSettings { $0.launchAtLogin = newValue } }
    }

    // MARK: - Engine-relevant settings (mirrored to config.json)

    var language: String {
        get { readSetting(\.dictation.language) }
        set { updateSettings { $0.dictation.language = newValue }; writeEngineConfig() }
    }

    var autoPunctuation: Bool {
        get { readSetting(\.dictation.autoPunctuation) }
        set { updateSettings { $0.dictation.autoPunctuation = newValue }; writeEngineConfig() }
    }

    var sttModel: String {
        get {
            STTModel.resolved(readSetting(\.models.speech),
                              languageScope: readSetting(\.models.languageScope),
                              ramGB: STTModel.physicalRAMGB)
        }
        set {
            updateSettings { $0.models.speech = newValue }
            preservesSetupModelChoice = true
            writeEngineConfig()
        }
    }

    /// Which languages the user dictates ("english" / "multilingual") —
    /// answered at onboarding; drives the recommended speech model and is
    /// projected into the engine's config as `language_scope`.
    var languageScope: String {
        get { readSetting(\.models.languageScope) }
        set { updateSettings { $0.models.languageScope = newValue }; writeEngineConfig() }
    }

    /// What Velora does to background media while foreground dictation owns the mic.
    /// Pure app-side behavior — no engine config projection.
    var soundWhileRecording: SoundWhileRecording {
        get { readSetting(\.dictation.soundWhileRecording) }
        set { updateSettings { $0.dictation.soundWhileRecording = newValue } }
    }

    /// The engine's selected cleanup model. Nil only before its first RAM-based
    /// recommendation; status/model-set events fill it in thereafter.
    var cleanupModel: String? {
        get {
            guard let model = engineConfigPayload()?["cleanup_model"] as? String,
                  !model.isEmpty else { return nil }
            return model
        }
        set {
            guard newValue != cleanupModel else { return }
            _ = Self.updateEngineConfig(at: engineConfigStorageURL) { payload in
                if let newValue, !newValue.isEmpty {
                    payload["cleanup_model"] = newValue
                } else {
                    payload.removeValue(forKey: "cleanup_model")
                }
            }
        }
    }

    /// The engine's config.json as last written, or nil when unreadable.
    func engineConfigPayload() -> [String: Any]? {
        Self.engineConfigLock.lock()
        defer { Self.engineConfigLock.unlock() }
        guard let data = try? Data(contentsOf: engineConfigStorageURL) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    var portableEngineSettings: SettingsDocument.Engine {
        readSetting(\.engine)
    }

    var cleanupEnabled: Bool {
        get { readSetting(\.engine.cleanupEnabled) }
        set { updateSettings { $0.engine.cleanupEnabled = newValue }; writeEngineConfig() }
    }

    /// The mode a dictation falls back to when no rule matches (Modes ›
    /// Set as default). The engine reads `default_mode` from config.json.
    var defaultModeName: String {
        get { readSetting(\.engine.defaultMode) }
        set { updateSettings { $0.engine.defaultMode = newValue }; writeEngineConfig() }
    }

    /// Whether the engine archives each dictation's audio clip under
    /// `~/.velora/audio` (enables History → Reprocess). Default on.
    var saveAudio: Bool {
        get { readSetting(\.dictation.saveAudio) }
        set { updateSettings { $0.dictation.saveAudio = newValue }; writeEngineConfig() }
    }

    /// Romanize non-English output — write Hindi/other non-Latin speech in the
    /// Latin alphabet (natural Hinglish) instead of the native script.
    /// When on, Velora learns spelling corrections from edits you make to its
    /// output (local only). No engine config write — the learning store is a
    /// separate file the engine merges.
    var learnFromEdits: Bool {
        get { readSetting(\.dictation.learnFromEdits) }
        set { updateSettings { $0.dictation.learnFromEdits = newValue } }
    }

    /// The user's typing speed in words per minute, used by the "time saved"
    /// metrics (Intelligence + History header). Default 40; clamped positive
    /// so a corrupted preference can't divide by zero.
    var typingWPM: Int {
        get { readSetting(\.dictation.typingWordsPerMinute) }
        set { updateSettings { $0.dictation.typingWordsPerMinute = max(1, newValue) } }
    }

    /// Grants owner-local CLI/MCP clients access to allow-listed history and
    /// stats. Status remains available while off so the CLI can explain it.
    var localAgentAccess: Bool {
        get { readLocalSetting(\.localAgentAccess) }
        set { updateLocalSettings { $0.localAgentAccess = newValue } }
    }

    /// Detection only suggests; capture always needs an explicit per-meeting
    /// confirmation regardless of this preference.
    var meetingSuggestions: Bool {
        get { readSetting(\.meetings.suggestions) }
        set { updateSettings { $0.meetings.suggestions = newValue } }
    }

    var meetingCalendar: Bool {
        get { readLocalSetting(\.meetingCalendar) }
        set { updateLocalSettings { $0.meetingCalendar = newValue } }
    }

    var meetingAudioRetentionDays: Int {
        get { readSetting(\.meetings.audioRetentionDays) }
        set { updateSettings { $0.meetings.audioRetentionDays = min(365, max(1, newValue)) } }
    }

    /// Custom guidance for meeting-note generation; empty uses the engine's
    /// built-in prompt. The engine always enforces the JSON notes schema on
    /// top of whatever is written here.
    var meetingNotesPrompt: String {
        get { readSetting(\.meetings.notesPrompt) }
        set {
            let bounded = SettingsDocument.Meetings.boundedNotesPrompt(newValue)
            updateSettings { $0.meetings.notesPrompt = bounded }
        }
    }

    /// Detect speech regions in meeting system audio so long silences can be
    /// skipped without inventing participant identities. Mirrored as
    /// `meeting_diarization`; the engine downloads its ~46 MB of ONNX models
    /// on first use, all local.
    var meetingDiarization: Bool {
        get { readSetting(\.meetings.diarization) }
        set { updateSettings { $0.meetings.diarization = newValue }; writeEngineConfig() }
    }

    /// Daily anonymous GitHub releases check (UpdateChecker documents the
    /// privacy contract). Off = Velora never talks to the network at all.
    var updateChecks: Bool {
        get { readSetting(\.updates.checkAutomatically) }
        set { updateSettings { $0.updates.checkAutomatically = newValue } }
    }

    /// When a daily check finds a release, download + verify + stage it
    /// silently and install on the next quit or restart (UpdateInstaller).
    var autoInstallUpdates: Bool {
        get { readSetting(\.updates.installAutomatically) }
        set { updateSettings { $0.updates.installAutomatically = newValue } }
    }

    var lastUpdateCheck: Date {
        get { Date(timeIntervalSince1970: readLocalSetting(\.lastUpdateCheck)) }
        set { updateLocalSettings { $0.lastUpdateCheck = max(0, newValue.timeIntervalSince1970) } }
    }

    var skippedUpdateVersion: String? {
        get { readLocalSetting(\.skippedUpdateVersion) }
        set { updateLocalSettings { $0.skippedUpdateVersion = newValue } }
    }

    var deferredUpdateVersion: String? {
        get { readLocalSetting(\.deferredUpdateVersion) }
        set { updateLocalSettings { $0.deferredUpdateVersion = newValue } }
    }

    var deferredUpdateUntil: Date {
        get { Date(timeIntervalSince1970: readLocalSetting(\.deferredUpdateUntil)) }
        set {
            updateLocalSettings {
                $0.deferredUpdateUntil = max(0, newValue.timeIntervalSince1970)
            }
        }
    }

    var cachedReleaseVersion: String? {
        get { readLocalSetting(\.cachedReleaseVersion) }
        set { updateLocalSettings { $0.cachedReleaseVersion = newValue } }
    }

    var cachedReleasePage: String? {
        get { readLocalSetting(\.cachedReleasePage) }
        set { updateLocalSettings { $0.cachedReleasePage = newValue } }
    }

    var cachedReleaseNotes: String? {
        get { readLocalSetting(\.cachedReleaseNotes) }
        set { updateLocalSettings { $0.cachedReleaseNotes = newValue } }
    }

    var cachedReleasePublishedAt: Date? {
        get {
            let timestamp = readLocalSetting(\.cachedReleasePublishedAt)
            return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
        }
        set {
            updateLocalSettings {
                $0.cachedReleasePublishedAt = max(
                    0, newValue?.timeIntervalSince1970 ?? 0)
            }
        }
    }

    var cachedReleaseAssetName: String? {
        get { readLocalSetting(\.cachedReleaseAssetName) }
        set { updateLocalSettings { $0.cachedReleaseAssetName = newValue } }
    }

    var cachedReleaseAssetURL: String? {
        get { readLocalSetting(\.cachedReleaseAssetURL) }
        set { updateLocalSettings { $0.cachedReleaseAssetURL = newValue } }
    }

    var cachedReleaseAssetSize: Int {
        get { readLocalSetting(\.cachedReleaseAssetSize) }
        set { updateLocalSettings { $0.cachedReleaseAssetSize = max(0, newValue) } }
    }

    func cacheRelease(
        version: String,
        page: String,
        notes: String,
        publishedAt: Date?,
        assetName: String?,
        assetURL: String?,
        assetSize: Int
    ) {
        updateLocalSettings {
            $0.cachedReleaseVersion = version
            $0.cachedReleasePage = page
            $0.cachedReleaseNotes = notes
            $0.cachedReleasePublishedAt = max(
                0, publishedAt?.timeIntervalSince1970 ?? 0)
            $0.cachedReleaseAssetName = assetName
            $0.cachedReleaseAssetURL = assetURL
            $0.cachedReleaseAssetSize = max(0, assetSize)
        }
    }

    /// Voice commands: an utterance that IS a command ("scratch that",
    /// "new line") executes instead of being pasted as text. App-side only.
    var voiceCommands: Bool {
        get { readSetting(\.dictation.voiceCommands) }
        set { updateSettings { $0.dictation.voiceCommands = newValue } }
    }

    var romanizeOutput: Bool {
        get { readSetting(\.dictation.romanizeOutput) }
        set { updateSettings { $0.dictation.romanizeOutput = newValue }; writeEngineConfig() }
    }

    /// Idle vocabulary mining: while nothing is happening, the engine's cleanup
    /// LLM extracts recurring names/jargon from recent dictations into an
    /// auto-learned vocabulary (all local). Mirrored as `vocab_mining`.
    var vocabMining: Bool {
        get { readSetting(\.dictation.vocabularyMining) }
        set { updateSettings { $0.dictation.vocabularyMining = newValue }; writeEngineConfig() }
    }

    /// Smart Terminal gate: long prose dictated into a terminal (AI chats like
    /// Claude Code) gets LLM cleanup; short command-like utterances stay
    /// verbatim. Mirrored as `smart_terminal`.
    var smartTerminal: Bool {
        get { readSetting(\.dictation.smartTerminal) }
        set { updateSettings { $0.dictation.smartTerminal = newValue }; writeEngineConfig() }
    }

    /// Bundle ids that should use CGEvent unicode typing instead of ⌘V paste
    /// (terminals and other paste-hostile apps). User-extendable.
    var typingFallbackApps: [String] {
        get { readSetting(\.dictation.typingFallbackApps) }
        set { updateSettings { $0.dictation.typingFallbackApps = newValue } }
    }

    static let defaultTypingFallbackApps = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.cmuxterm.app",
    ]

    // MARK: - Portable settings transfer

    /// JSON users can keep in source control or move to another Mac. Machine
    /// state and local security grants never enter this document.
    func exportSettingsData() throws -> Data {
        settingsLock.lock()
        let portable = settingsDocument
        settingsLock.unlock()
        return try SettingsDocumentCodec.encode(portable)
    }

    /// Parses and validates the entire file without changing current settings.
    /// The Settings UI uses this before showing its overwrite confirmation.
    static func portableSettings(from data: Data) throws -> SettingsDocument.PortableSettings {
        try SettingsDocumentCodec.decode(data).settings
    }

    /// Atomically replaces portable preferences; local state lives elsewhere.
    /// Callers apply runtime side effects (hotkeys, HUD, appearance, engine
    /// reload) only after this succeeds, so malformed or unwritable imports
    /// cannot leave the app half-configured.
    func applyPortableSettings(_ imported: SettingsDocument.PortableSettings) throws {
        settingsMutationLock.lock()
        defer { settingsMutationLock.unlock() }
        settingsLock.lock()
        if let blockError = settingsWriteBlockError {
            settingsLock.unlock()
            throw blockError
        }
        let previous = settingsDocument
        let previousWriteBlockError = settingsWriteBlockError
        let previousData = (try? Data(contentsOf: settingsStorageURL))
            ?? (try? SettingsDocumentCodec.encode(previous))
        let recoveryURL = settingsStorageURL.deletingPathExtension()
            .appendingPathExtension("import-backup.json")
        var candidate = settingsDocument
        candidate.settings = imported
        do {
            if let previousData {
                try previousData.write(to: recoveryURL, options: .atomic)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: recoveryURL.path)
            }
            try persistSettingsDocument(candidate)
            settingsDocument = candidate
            settingsWriteBlockError = nil
            settingsLock.unlock()
        } catch {
            settingsLock.unlock()
            try? FileManager.default.removeItem(at: recoveryURL)
            throw error
        }
        guard writeEngineConfig() else {
            settingsLock.lock()
            var rollbackFailed = false
            do {
                if let previousData {
                    try previousData.write(to: settingsStorageURL, options: .atomic)
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: 0o600], ofItemAtPath: settingsStorageURL.path)
                    writeSettingsBackup(previousData)
                } else {
                    try persistSettingsDocument(previous)
                }
                settingsDocument = previous
                settingsWriteBlockError = previousWriteBlockError
                try? FileManager.default.removeItem(at: recoveryURL)
            } catch {
                settingsWriteBlockError = .couldNotSave
                rollbackFailed = true
                NSLog("Velora: failed to roll back settings after engine projection failed: \(error)")
            }
            settingsLock.unlock()
            if rollbackFailed { throw SettingsDocumentError.rollbackFailed }
            _ = writeEngineConfig()
            throw SettingsDocumentError.engineProjectionFailed
        }
        preservesSetupModelChoice = true
        try? FileManager.default.removeItem(at: recoveryURL)
    }

    // MARK: - config.json for the engine

    /// Reads only the user-owned manual dictionary keys. Invalid legacy values
    /// are ignored so they cannot become prompt-active during migration.
    static func manualDictionarySnapshot(at url: URL = configFileURL) -> ManualDictionarySnapshot {
        engineConfigLock.lock()
        defer { engineConfigLock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ManualDictionarySnapshot(vocabulary: [], replacements: [:]) }
        var snapshot = ManualDictionarySnapshot(
            vocabulary: validatedTerms((payload["vocabulary"] as? [String]) ?? []),
            replacements: validatedRules((payload["replacements"] as? [String: String]) ?? [:]))
        for (mode, terms) in (payload["mode_vocabulary"] as? [String: [String]]) ?? [:] {
            let scoped = validatedTerms(terms)
            if !scoped.isEmpty { snapshot.modeVocabulary[mode] = scoped }
        }
        for (mode, rules) in (payload["mode_replacements"] as? [String: [String: String]]) ?? [:] {
            let scoped = validatedRules(rules)
            if !scoped.isEmpty { snapshot.modeReplacements[mode] = scoped }
        }
        return snapshot
    }

    /// Atomically replaces only manual vocabulary/replacements and their
    /// mode-scoped tables, preserving every engine/app setting and unknown
    /// future key in config.json. A mode whose words and rules are all gone
    /// loses its key.
    @discardableResult
    static func applyManualDictionary(
        _ snapshot: ManualDictionarySnapshot,
        at url: URL = configFileURL
    ) -> Bool {
        guard let vocabulary = strictTerms(snapshot.vocabulary),
              let replacements = strictRules(snapshot.replacements) else { return false }
        var modeVocabulary: [String: [String]] = [:]
        for (mode, terms) in snapshot.modeVocabulary {
            let key = DictionaryScope.key(mode)
            guard !key.isEmpty, let scoped = strictTerms(terms) else { return false }
            if !scoped.isEmpty { modeVocabulary[key] = scoped }
        }
        var modeReplacements: [String: [String: String]] = [:]
        for (mode, rules) in snapshot.modeReplacements {
            let key = DictionaryScope.key(mode)
            guard !key.isEmpty, let scoped = strictRules(rules) else { return false }
            if !scoped.isEmpty { modeReplacements[key] = scoped }
        }
        return updateEngineConfig(at: url) { payload in
            payload["vocabulary"] = vocabulary
            payload["replacements"] = replacements
            payload["mode_vocabulary"] = modeVocabulary
            payload["mode_replacements"] = modeReplacements
        }
    }

    private static func strictTerms(_ terms: [String]) -> [String]? {
        var result: [String] = []
        var seen: Set<String> = []
        for rawTerm in terms {
            guard let term = try? DictionaryValue(rawTerm) else { return nil }
            if seen.insert(term.normalized).inserted { result.append(term.text) }
        }
        return result
    }

    private static func strictRules(_ rules: [String: String]) -> [String: String]? {
        var result: [String: String] = [:]
        for (rawHeard, rawWritten) in rules {
            guard let heard = try? DictionaryValue(rawHeard),
                  let written = try? DictionaryValue(rawWritten) else { return nil }
            result[heard.normalized] = written.text
        }
        return result
    }

    private static func validatedRules(_ rules: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (rawHeard, rawWritten) in rules {
            guard let heard = try? DictionaryValue(rawHeard),
                  let written = try? DictionaryValue(rawWritten) else { continue }
            result[heard.normalized] = written.text
        }
        return result
    }

    /// Ensures `~/.velora` exists (socket home, config, history) with owner-only
    /// permissions — it holds every transcript and the engine socket.
    @discardableResult
    func ensureVeloraDirectory() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: Self.veloraDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: Self.veloraDirectory.path)
            return true
        } catch {
            NSLog("Velora: failed to create ~/.velora: \(error)")
            return false
        }
    }

    /// Read-modify-writes the engine-facing config file: only the app-owned
    /// keys (stt_model, language, auto_punctuation, save_audio,
    /// romanize_output, vocab_mining, smart_terminal) are updated; engine-owned
    /// keys (cleanup model, vocabulary, replacements, …) are preserved.
    /// The engine reads this at startup and on `reload_config`.
    @discardableResult
    func writeEngineConfig() -> Bool {
        return Self.updateEngineConfig(at: engineConfigStorageURL) { payload in
            payload["stt_model"] = self.sttModel
            payload["language_scope"] = self.languageScope
            payload["follow_keyboard_language"] = self.followKeyboardLanguage
            payload["keyboard_routes"] = self.keyboardSpeechRoutes.mapValues {
                ["language": $0.language, "model": $0.model]
            }
            payload["memory_policy"] = self.cleanupMemoryPolicy.rawValue
            payload["cleanup_idle_minutes"] = self.cleanupIdleMinutes
            payload["language"] = self.language
            payload["remove_hesitations"] = self.removeHesitations
            payload["auto_punctuation"] = self.autoPunctuation
            payload["save_audio"] = self.saveAudio
            payload["romanize_output"] = self.romanizeOutput
            payload["vocab_mining"] = self.vocabMining
            payload["smart_terminal"] = self.smartTerminal
            payload["meeting_diarization"] = self.meetingDiarization
            let engine = self.readSetting(\.engine)
            payload["cleanup_enabled"] = engine.cleanupEnabled
            payload["default_mode"] = engine.defaultMode
            payload["streaming_cleanup"] = engine.streamingCleanup
            payload["max_recording_s"] = engine.maximumRecordingSeconds
            payload["audio_retention_days"] = engine.audioRetentionDays
            payload["audio_max_mb"] = engine.audioMaximumMegabytes
        }
    }

    /// Writes config.json only if it does not exist yet (first launch).
    func writeEngineConfigIfMissing() {
        guard !FileManager.default.fileExists(atPath: engineConfigStorageURL.path) else { return }
        writeEngineConfig()
    }

    @discardableResult
    private static func updateEngineConfig(
        at url: URL,
        _ mutation: (inout [String: Any]) -> Void
    ) -> Bool {
        engineConfigLock.lock()
        defer { engineConfigLock.unlock() }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            NSLog("Velora: failed to create config directory: \(error)")
            return false
        }

        // The Python engine uses this same advisory lock. Holding it across the
        // full read/mutate/write prevents two otherwise-atomic renames from
        // losing whichever process wrote first.
        let lockURL = url.appendingPathExtension("lock")
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lockFD >= 0 else {
            NSLog("Velora: failed to open config.json.lock")
            return false
        }
        defer { Darwin.close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            NSLog("Velora: failed to lock config.json.lock")
            return false
        }
        defer { _ = flock(lockFD, LOCK_UN) }

        var payload: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let existing = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                NSLog("Velora: refusing to overwrite unreadable config.json")
                return false
            }
            payload = existing
        }
        mutation(&payload)
        do {
            let data = try JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            NSLog("Velora: failed to write config.json: \(error)")
            return false
        }
    }

    // MARK: - Writing backend

    /// Where cleanup runs. These keys live only in the engine's config.json,
    /// so a hand edit of that file is honoured and nothing re-projects over
    /// it. After a change, send the engine `reload_config`.
    struct WritingBackend: Equatable {
        /// "local" (on this Mac, the default), "ollama", or "cli".
        var backend = "local"
        /// The Ollama tag to use; empty lets the engine pick the recommended one.
        var ollamaModel = ""
        /// "claude", "codex", "pi", or "gemini".
        var cli = ""

        static let backends = ["local", "ollama", "cli"]
        static let clis = ["claude", "codex", "pi", "gemini"]
    }

    var writingBackend: WritingBackend {
        get {
            var value = WritingBackend()
            guard let payload = engineConfigPayload() else { return value }
            if let backend = payload["cleanup_backend"] as? String,
               WritingBackend.backends.contains(backend) { value.backend = backend }
            if let model = payload["cleanup_ollama_model"] as? String, model.count <= 256 {
                value.ollamaModel = model
            }
            if let cli = payload["cleanup_cli"] as? String, WritingBackend.clis.contains(cli) {
                value.cli = cli
            }
            return value
        }
        set {
            Self.updateEngineConfig(at: engineConfigStorageURL) { payload in
                payload["cleanup_backend"] =
                    WritingBackend.backends.contains(newValue.backend) ? newValue.backend : "local"
                payload["cleanup_ollama_model"] = newValue.ollamaModel
                payload["cleanup_cli"] = WritingBackend.clis.contains(newValue.cli) ? newValue.cli : ""
            }
        }
    }

    private static func validatedTerms(_ terms: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for rawTerm in terms {
            guard let term = try? DictionaryValue(rawTerm),
                  seen.insert(term.normalized).inserted else { continue }
            result.append(term.text)
        }
        return result
    }
}
