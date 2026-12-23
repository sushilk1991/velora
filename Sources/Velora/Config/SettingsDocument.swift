import CoreGraphics
import Foundation

/// Stable, human-readable settings document stored at `~/.velora/settings.json`.
///
/// Every value in this file is safe and useful to move to another Mac.
/// Machine state and security-sensitive grants remain in the macOS preferences
/// domain and are never decoded from this document.
struct SettingsDocument: Codable, Equatable {
    static let formatIdentifier = "velora-settings"
    static let currentVersion = 2

    var format: String = formatIdentifier
    var version: Int = currentVersion
    var settings: PortableSettings

    static var defaults: SettingsDocument {
        SettingsDocument(settings: .defaults)
    }
}

extension SettingsDocument {
    struct PortableSettings: Codable, Equatable {
        var general: General
        var hud: HUD
        var dictation: Dictation
        var models: Models
        var engine: Engine
        var meetings: Meetings
        var shortcuts: Shortcuts
        var updates: Updates

        static let defaults = PortableSettings(
            general: .defaults,
            hud: .defaults,
            dictation: .defaults,
            models: .defaults,
            engine: .defaults,
            meetings: .defaults,
            shortcuts: .defaults,
            updates: .defaults)
    }

    struct General: Codable, Equatable {
        var appearance: String
        var soundsEnabled: Bool
        var soundVolume: Double
        var interfaceLanguage: InterfaceLanguage = .english
        var soundSet: SoundSet = .classic

        static let defaults = General(
            appearance: "system", soundsEnabled: true, soundVolume: 40)

        init(appearance: String, soundsEnabled: Bool, soundVolume: Double,
             interfaceLanguage: InterfaceLanguage = .english, soundSet: SoundSet = .classic) {
            self.appearance = appearance
            self.soundsEnabled = soundsEnabled
            self.soundVolume = soundVolume
            self.interfaceLanguage = interfaceLanguage
            self.soundSet = soundSet
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            appearance = try container.decode(String.self, forKey: .appearance)
            soundsEnabled = try container.decode(Bool.self, forKey: .soundsEnabled)
            soundVolume = try container.decode(Double.self, forKey: .soundVolume)
            interfaceLanguage = try container.decodeIfPresent(InterfaceLanguage.self, forKey: .interfaceLanguage) ?? .english
            soundSet = try container.decodeIfPresent(SoundSet.self, forKey: .soundSet) ?? .classic
        }
    }

    struct HUD: Codable, Equatable {
        var position: HUDPosition
        var customOrigin: NormalizedPoint?
        var customEdge: HUDEdge
        var alwaysVisible: Bool
        /// "Show pill": false after "Hide Pill" — no HUD state orders the
        /// panel on screen until the user brings it back from Settings or
        /// the menubar. Dictation keeps working underneath.
        var visible: Bool

        static let defaults = HUD(
            position: .bottomRight, customOrigin: nil,
            customEdge: .center, alwaysVisible: true, visible: true)

        init(position: HUDPosition, customOrigin: NormalizedPoint?,
             customEdge: HUDEdge, alwaysVisible: Bool, visible: Bool) {
            self.position = position
            self.customOrigin = customOrigin
            self.customEdge = customEdge
            self.alwaysVisible = alwaysVisible
            self.visible = visible
        }

        // `visible` arrived after 0.22 — settings.json files written by
        // older builds lack the key and must keep importing as "shown".
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            position = try container.decode(HUDPosition.self, forKey: .position)
            customOrigin = try container.decodeIfPresent(
                NormalizedPoint.self, forKey: .customOrigin)
            customEdge = try container.decode(HUDEdge.self, forKey: .customEdge)
            alwaysVisible = try container.decode(Bool.self, forKey: .alwaysVisible)
            visible = try container.decodeIfPresent(Bool.self, forKey: .visible) ?? true
        }
    }

    struct Dictation: Codable, Equatable {
        var language: String
        var delivery: DictationDelivery = .pasteAndKeep
        var removeHesitations: Bool = false
        var showLiveWords: Bool = false
        var autoSendKey: AutoSendKey = .returnKey
        var autoSendBlockedApps: [String] = AppConfig.defaultAutoSendBlockedApps
        var autoPunctuation: Bool
        var saveAudio: Bool
        var romanizeOutput: Bool
        var learnFromEdits: Bool
        var vocabularyMining: Bool
        var smartTerminal: Bool
        var voiceCommands: Bool
        /// What Velora does to background playback while recording dictation.
        var soundWhileRecording: SoundWhileRecording
        var typingFallbackApps: [String]
        var typingWordsPerMinute: Int

        static let defaults = Dictation(
            language: "auto",
            autoPunctuation: true,
            saveAudio: true,
            romanizeOutput: false,
            learnFromEdits: true,
            vocabularyMining: true,
            smartTerminal: true,
            voiceCommands: true,
            soundWhileRecording: .muffle,
            typingFallbackApps: AppConfig.defaultTypingFallbackApps,
            typingWordsPerMinute: 40)

        // `soundWhileRecording` replaced `duckOtherAudio` — settings.json files
        // written by older builds lack the key and adopt the new `.muffle` default.
        init(
            language: String,
            autoPunctuation: Bool,
            saveAudio: Bool,
            romanizeOutput: Bool,
            learnFromEdits: Bool,
            vocabularyMining: Bool,
            smartTerminal: Bool,
            voiceCommands: Bool,
            soundWhileRecording: SoundWhileRecording = .muffle,
            typingFallbackApps: [String],
            typingWordsPerMinute: Int
        ) {
            self.language = language
            self.autoPunctuation = autoPunctuation
            self.saveAudio = saveAudio
            self.romanizeOutput = romanizeOutput
            self.learnFromEdits = learnFromEdits
            self.vocabularyMining = vocabularyMining
            self.smartTerminal = smartTerminal
            self.voiceCommands = voiceCommands
            self.soundWhileRecording = soundWhileRecording
            self.typingFallbackApps = typingFallbackApps
            self.typingWordsPerMinute = typingWordsPerMinute
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            language = try container.decode(String.self, forKey: .language)
            delivery = try container.decodeIfPresent(DictationDelivery.self, forKey: .delivery) ?? .pasteAndKeep
            removeHesitations = try container.decodeIfPresent(Bool.self, forKey: .removeHesitations) ?? false
            showLiveWords = try container.decodeIfPresent(Bool.self, forKey: .showLiveWords) ?? false
            autoSendKey = try container.decodeIfPresent(AutoSendKey.self, forKey: .autoSendKey) ?? .returnKey
            autoSendBlockedApps = try container.decodeIfPresent([String].self, forKey: .autoSendBlockedApps)
                ?? AppConfig.defaultAutoSendBlockedApps
            autoPunctuation = try container.decode(Bool.self, forKey: .autoPunctuation)
            saveAudio = try container.decode(Bool.self, forKey: .saveAudio)
            romanizeOutput = try container.decode(Bool.self, forKey: .romanizeOutput)
            learnFromEdits = try container.decode(Bool.self, forKey: .learnFromEdits)
            vocabularyMining = try container.decode(Bool.self, forKey: .vocabularyMining)
            smartTerminal = try container.decode(Bool.self, forKey: .smartTerminal)
            voiceCommands = try container.decode(Bool.self, forKey: .voiceCommands)
            soundWhileRecording = try container.decodeIfPresent(
                SoundWhileRecording.self, forKey: .soundWhileRecording) ?? .muffle
            typingFallbackApps = try container.decode([String].self, forKey: .typingFallbackApps)
            typingWordsPerMinute = try container.decode(Int.self, forKey: .typingWordsPerMinute)
        }
    }

    struct Models: Codable, Equatable {
        var speech: String
        /// Which languages the user dictates — picked at onboarding, drives
        /// the recommended speech model ("english" → the small fast English
        /// tier; "multilingual" → Qwen3-ASR fitted to RAM).
        var languageScope: String
        var followKeyboardLanguage: Bool = false
        var keyboardRoutes: [String: KeyboardSpeechRoute] = [:]

        static let defaults = Models(
            speech: STTModel.defaultID, languageScope: "multilingual")

        // `languageScope` arrived after 0.30 — older files decode as
        // "multilingual", which is the behavior they were written with.
        init(speech: String, languageScope: String = "multilingual") {
            self.speech = speech
            self.languageScope = languageScope
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            speech = try container.decode(String.self, forKey: .speech)
            languageScope = try container.decodeIfPresent(
                String.self, forKey: .languageScope) ?? "multilingual"
            followKeyboardLanguage = try container.decodeIfPresent(Bool.self, forKey: .followKeyboardLanguage) ?? false
            keyboardRoutes = try container.decodeIfPresent([String: KeyboardSpeechRoute].self, forKey: .keyboardRoutes) ?? [:]
        }
    }

    /// User-tunable engine values that already lived in config.json even when
    /// no Settings control exposed them. Keeping them typed here makes the
    /// portable document complete without treating dictionary data as settings.
    struct Engine: Codable, Equatable {
        static let legacyMaximumRecordingSeconds: Double = 300
        static let defaultMaximumRecordingSeconds: Double = 3_600

        var cleanupEnabled: Bool
        var memoryPolicy: CleanupMemoryPolicy = .automatic
        var cleanupIdleMinutes: Double = 5
        var defaultMode: String
        var streamingCleanup: Bool
        var maximumRecordingSeconds: Double
        var audioRetentionDays: Double
        var audioMaximumMegabytes: Double

        static let defaults = Engine(
            cleanupEnabled: true,
            defaultMode: "Default",
            streamingCleanup: true,
            maximumRecordingSeconds: defaultMaximumRecordingSeconds,
            audioRetentionDays: 180,
            audioMaximumMegabytes: 4096)

        init(cleanupEnabled: Bool, defaultMode: String, streamingCleanup: Bool,
             maximumRecordingSeconds: Double, audioRetentionDays: Double,
             audioMaximumMegabytes: Double) {
            self.cleanupEnabled = cleanupEnabled
            self.defaultMode = defaultMode
            self.streamingCleanup = streamingCleanup
            self.maximumRecordingSeconds = maximumRecordingSeconds
            self.audioRetentionDays = audioRetentionDays
            self.audioMaximumMegabytes = audioMaximumMegabytes
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cleanupEnabled = try c.decode(Bool.self, forKey: .cleanupEnabled)
            defaultMode = try c.decode(String.self, forKey: .defaultMode)
            streamingCleanup = try c.decode(Bool.self, forKey: .streamingCleanup)
            maximumRecordingSeconds = try c.decode(Double.self, forKey: .maximumRecordingSeconds)
            audioRetentionDays = try c.decode(Double.self, forKey: .audioRetentionDays)
            audioMaximumMegabytes = try c.decode(Double.self, forKey: .audioMaximumMegabytes)
            memoryPolicy = try c.decodeIfPresent(CleanupMemoryPolicy.self, forKey: .memoryPolicy) ?? .automatic
            cleanupIdleMinutes = try c.decodeIfPresent(Double.self, forKey: .cleanupIdleMinutes) ?? 5
        }
    }

    struct Meetings: Codable, Equatable {
        /// Counted in Unicode scalars, matching Python's `len()` on the
        /// engine side — a grapheme count would let emoji/Indic text pass
        /// here and overrun the wire contract.
        static let notesPromptMaximumLength = 8_000

        static func boundedNotesPrompt(_ value: String) -> String {
            guard value.unicodeScalars.count > notesPromptMaximumLength else { return value }
            var view = String.UnicodeScalarView()
            view.append(contentsOf: value.unicodeScalars.prefix(notesPromptMaximumLength))
            return String(view)
        }

        var suggestions: Bool
        var audioRetentionDays: Int
        var diarization: Bool
        /// Custom meeting-notes guidance sent to the engine; empty means the
        /// built-in prompt.
        var notesPrompt: String

        static let defaults = Meetings(
            suggestions: true, audioRetentionDays: 30, diarization: true,
            notesPrompt: "")
    }

    struct Shortcuts: Codable, Equatable {
        var dictation: Hotkey
        var secondDictation: Hotkey = .f19
        var secondDictationEnabled: Bool = false
        var editSelection: Hotkey
        var voiceEdit: Bool
        /// One-shot selected-text spelling, punctuation, and grammar repair.
        var proofreadSelection: Hotkey
        var proofreadEnabled: Bool
        /// Stream Typing writes provisional speech at the owned cursor.
        var streamTyping: Hotkey
        var streamTypingEnabled: Bool
        /// Dictate & Send: hold, see live words, release to paste and press Return.
        var dictateAndSend: Hotkey = .controlShiftReturn
        var dictateAndSendEnabled: Bool = true
        /// Pressed during an active ordinary dictation to stop, paste, and send.
        var sendWhileRecording: Hotkey = .space
        var sendWhileRecordingEnabled: Bool = true
        var behavior: HotkeyMode
        /// Action Mode: hold, speak a command, Velora carries it out.
        var action: Hotkey
        var actionsEnabled: Bool
        /// Run Actions against a background window (via the user-installed
        /// Cua Driver) instead of taking over the screen, when possible.
        var backgroundActions: Bool
        /// Opt-in: allow Action Mode to execute safe `/bin/zsh` commands and
        /// orchestrate local coding agents (`claude`, `codex`, `pi`, `opencode`).
        var actionShellAccess: Bool = false
        /// Which model plans actions (`ActionBrain.Backend`). `"local"` keeps
        /// screen text on this Mac; every other choice is opt-in.
        var actionBrainBackend: String = "local"
        /// Used while the backend is `"ollama"`. A `-cloud` model runs on
        /// Ollama's servers.
        var actionOllamaHost = ActionBrain.defaultOllamaHost
        var actionOllamaModel = ActionBrain.defaultOllamaModel

        static let defaults = Shortcuts(
            dictation: .rightOption,
            editSelection: .optionShiftE,
            voiceEdit: true,
            proofreadSelection: .controlShiftG,
            proofreadEnabled: true,
            streamTyping: .controlShiftS,
            streamTypingEnabled: true,
            behavior: .hold,
            action: .controlShiftA,
            actionsEnabled: true,
            backgroundActions: true,
            dictateAndSend: .controlShiftReturn,
            dictateAndSendEnabled: true,
            actionShellAccess: false,
            actionBrainBackend: "local")

        // Older settings have neither Stream Typing nor Action Mode keys;
        // decoding fills them rather than resetting unrelated preferences.
        init(dictation: Hotkey, editSelection: Hotkey, voiceEdit: Bool,
             proofreadSelection: Hotkey, proofreadEnabled: Bool,
             streamTyping: Hotkey, streamTypingEnabled: Bool,
             behavior: HotkeyMode, action: Hotkey, actionsEnabled: Bool,
             backgroundActions: Bool,
             dictateAndSend: Hotkey = .controlShiftReturn,
             dictateAndSendEnabled: Bool = true,
             sendWhileRecording: Hotkey = .space,
             sendWhileRecordingEnabled: Bool = true,
             actionShellAccess: Bool = false,
             actionBrainBackend: String = "local") {
            self.dictation = dictation
            self.editSelection = editSelection
            self.voiceEdit = voiceEdit
            self.proofreadSelection = proofreadSelection
            self.proofreadEnabled = proofreadEnabled
            self.streamTyping = streamTyping
            self.streamTypingEnabled = streamTypingEnabled
            self.behavior = behavior
            self.action = action
            self.actionsEnabled = actionsEnabled
            self.backgroundActions = backgroundActions
            self.dictateAndSend = dictateAndSend
            self.dictateAndSendEnabled = dictateAndSendEnabled
            self.sendWhileRecording = sendWhileRecording
            self.sendWhileRecordingEnabled = sendWhileRecordingEnabled
            self.actionShellAccess = actionShellAccess
            self.actionBrainBackend = actionBrainBackend
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            dictation = try container.decode(Hotkey.self, forKey: .dictation)
            secondDictation = try container.decodeIfPresent(Hotkey.self, forKey: .secondDictation) ?? .f19
            secondDictationEnabled = try container.decodeIfPresent(Bool.self, forKey: .secondDictationEnabled) ?? false
            editSelection = try container.decode(Hotkey.self, forKey: .editSelection)
            voiceEdit = try container.decode(Bool.self, forKey: .voiceEdit)
            behavior = try container.decode(HotkeyMode.self, forKey: .behavior)
            action = try container.decodeIfPresent(Hotkey.self, forKey: .action)
                ?? Shortcuts.defaultActionHotkey
            actionsEnabled = try container.decodeIfPresent(
                Bool.self, forKey: .actionsEnabled) ?? true
            backgroundActions = try container.decodeIfPresent(
                Bool.self, forKey: .backgroundActions) ?? true
            actionShellAccess = try container.decodeIfPresent(
                Bool.self, forKey: .actionShellAccess) ?? false
            actionBrainBackend = ActionBrain.Backend(rawValue: (try container.decodeIfPresent(
                String.self, forKey: .actionBrainBackend) ?? "").lowercased())?.rawValue ?? "local"
            actionOllamaHost = ActionBrain.cleanHost(try container.decodeIfPresent(
                String.self, forKey: .actionOllamaHost) ?? "") ?? ActionBrain.defaultOllamaHost
            actionOllamaModel = ActionBrain.cleanModel(try container.decodeIfPresent(
                String.self, forKey: .actionOllamaModel) ?? "") ?? ActionBrain.defaultOllamaModel
            streamTyping = try container.decodeIfPresent(
                Hotkey.self, forKey: .streamTyping)
                ?? Shortcuts.defaultStreamHotkey(
                    excluding: [dictation, editSelection, action])
            streamTypingEnabled = try container.decodeIfPresent(
                Bool.self, forKey: .streamTypingEnabled) ?? true
            proofreadSelection = try container.decodeIfPresent(
                Hotkey.self, forKey: .proofreadSelection)
                ?? Shortcuts.defaultProofreadHotkey(
                    excluding: [dictation, editSelection, streamTyping, action])
            proofreadEnabled = try container.decodeIfPresent(
                Bool.self, forKey: .proofreadEnabled) ?? true
            dictateAndSend = try container.decodeIfPresent(
                Hotkey.self, forKey: .dictateAndSend)
                ?? Shortcuts.defaultDictateAndSendHotkey(
                    excluding: [dictation, editSelection, proofreadSelection,
                                streamTyping, action])
            dictateAndSendEnabled = try container.decodeIfPresent(
                Bool.self, forKey: .dictateAndSendEnabled) ?? true
            sendWhileRecording = try container.decodeIfPresent(
                Hotkey.self, forKey: .sendWhileRecording) ?? .space
            sendWhileRecordingEnabled = try container.decodeIfPresent(
                Bool.self, forKey: .sendWhileRecordingEnabled) ?? true
        }

        static let defaultActionHotkey = Hotkey.controlShiftA

        var actionBrain: ActionBrain {
            get {
                ActionBrain(
                    backend: ActionBrain.Backend(rawValue: actionBrainBackend) ?? .local,
                    ollamaHost: actionOllamaHost, ollamaModel: actionOllamaModel)
            }
            set {
                actionBrainBackend = newValue.backend.rawValue
                actionOllamaHost = newValue.ollamaHost
                actionOllamaModel = newValue.ollamaModel
            }
        }

        /// Restore only dictation preferences. A reserved default must not
        /// silently displace another feature or leave a partially reset UI.
        func restoringDictationDefaults() -> Shortcuts? {
            guard ![editSelection, proofreadSelection, streamTyping, action, dictateAndSend]
                .contains(.rightOption) else {
                return nil
            }
            var restored = self
            restored.dictation = .rightOption
            restored.secondDictationEnabled = false
            restored.secondDictation = .f19
            restored.behavior = .hold
            return restored
        }

        static func defaultDictateAndSendHotkey(excluding used: [Hotkey]) -> Hotkey {
            [Hotkey.controlShiftReturn, .f19, .fnGlobe, .optionShiftA,
             .controlShiftG, .controlShiftS, .controlShiftA, .optionShiftE]
                .first { !used.contains($0) } ?? .controlShiftReturn
        }

        static func defaultProofreadHotkey(excluding used: [Hotkey]) -> Hotkey {
            [Hotkey.controlShiftG, .f19, .optionShiftA,
             .controlShiftA, .controlShiftS, .optionShiftE]
                .first { !used.contains($0) } ?? .controlShiftG
        }

        static func defaultStreamHotkey(excluding used: [Hotkey]) -> Hotkey {
            // A pre-Stream settings file can already use the new default.
            // Choose a deterministic spare instead of invalidating and
            // resetting the user's whole settings document.
            [Hotkey.controlShiftS, .f19, .fnGlobe, .optionShiftA,
             .controlShiftA, .optionShiftE, .rightOption]
                .first { !used.contains($0) } ?? .controlShiftS
        }
    }

    struct Updates: Codable, Equatable {
        var checkAutomatically: Bool
        var installAutomatically: Bool

        static let defaults = Updates(
            checkAutomatically: true, installAutomatically: false)
    }

    /// Machine-only preferences kept in UserDefaults, never SettingsDocument.
    struct MachineLocalSettings: Equatable {
        var onboardingComplete: Bool
        var inputDeviceUid: String?
        /// The microphone that actually delivered audio for the last take. Used
        /// only as a fallback in the resolve ladder, so a broken or unplugged
        /// choice does not strand the app on "first connected".
        var inputDeviceLastUid: String?
        /// Microphones the user picked explicitly, most recent first. Keeps two
        /// devices in rotation (desk mic, headset) without re-picking each time.
        var inputDeviceRecentUids: [String]
        /// Microphones never to select automatically.
        var excludedInputDeviceUids: [String]
        var localAgentAccess: Bool
        var meetingCalendar: Bool
        var launchAtLogin: Bool
        var lastUpdateCheck: Double
        var skippedUpdateVersion: String?
        var deferredUpdateVersion: String?
        var deferredUpdateUntil: Double
        var cachedReleaseVersion: String?
        var cachedReleasePage: String?
        var cachedReleaseNotes: String?
        var cachedReleasePublishedAt: Double
        var cachedReleaseAssetName: String?
        var cachedReleaseAssetURL: String?
        var cachedReleaseAssetSize: Int

        static let defaults = MachineLocalSettings(
            onboardingComplete: false,
            inputDeviceUid: nil,
            inputDeviceLastUid: nil,
            inputDeviceRecentUids: [],
            excludedInputDeviceUids: [],
            localAgentAccess: false,
            meetingCalendar: false,
            launchAtLogin: false,
            lastUpdateCheck: 0,
            skippedUpdateVersion: nil,
            deferredUpdateVersion: nil,
            deferredUpdateUntil: 0,
            cachedReleaseVersion: nil,
            cachedReleasePage: nil,
            cachedReleaseNotes: nil,
            cachedReleasePublishedAt: 0,
            cachedReleaseAssetName: nil,
            cachedReleaseAssetURL: nil,
            cachedReleaseAssetSize: 0)
    }

    struct NormalizedPoint: Codable, Equatable {
        var x: Double
        var y: Double
    }
}

extension SettingsDocument.Meetings {
    private enum CodingKeys: String, CodingKey {
        // A 0.12.0 build briefly wrote an `end_action` key here; it is
        // intentionally absent so it decodes as unknown and is ignored —
        // end-of-meeting behavior is decided by evidence, not preference.
        case suggestions, audioRetentionDays, diarization, notesPrompt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        suggestions = try container.decode(Bool.self, forKey: .suggestions)
        audioRetentionDays = try container.decode(Int.self, forKey: .audioRetentionDays)
        diarization = try container.decode(Bool.self, forKey: .diarization)
        // Added after 0.11 — settings.json files written by older builds
        // lack this key and must keep importing cleanly.
        notesPrompt = try container.decodeIfPresent(String.self, forKey: .notesPrompt) ?? ""
    }
}

enum SettingsDocumentError: Error, LocalizedError, Equatable {
    case invalidFile
    case unsupportedVersion(Int)
    case invalidValue(String)
    case couldNotSave
    case engineProjectionFailed
    case rollbackFailed
    case shortcutConflict

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            return L10n.text("This isn't a valid Velora settings file.")
        case .unsupportedVersion(let version):
            return L10n.format("This settings file uses version %@, which this version of Velora can't import.", String(version))
        case .invalidValue(let field):
            return L10n.format("The settings file contains an invalid value for %@.", field)
        case .couldNotSave:
            return L10n.text("Velora couldn't save the imported settings on this Mac.")
        case .engineProjectionFailed:
            return L10n.text("Velora couldn't update the engine configuration, so your previous settings were restored.")
        case .rollbackFailed:
            return L10n.text("Velora couldn't update the engine configuration or restore settings.json. A recovery copy remains beside it as settings.import-backup.json.")
        case .shortcutConflict:
            return L10n.text("Right Option is assigned to another feature. Change that shortcut before restoring dictation defaults.")
        }
    }
}

enum SettingsDocumentCodec {
    static func sourceVersion(_ data: Data) throws -> Int {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["format"] as? String == SettingsDocument.formatIdentifier,
              let version = root["version"] as? Int
        else { throw SettingsDocumentError.invalidFile }
        return version
    }

    static func decode(_ data: Data) throws -> SettingsDocument {
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["format"] as? String == SettingsDocument.formatIdentifier,
              let version = root["version"] as? Int
        else { throw SettingsDocumentError.invalidFile }

        guard version <= SettingsDocument.currentVersion else {
            throw SettingsDocumentError.unsupportedVersion(version)
        }
        switch version {
        case 1:
            migrateVersion1To2(&root)
        case SettingsDocument.currentVersion:
            break
        default:
            throw SettingsDocumentError.invalidFile
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let document: SettingsDocument
        do {
            let migratedData = try JSONSerialization.data(withJSONObject: root)
            document = try decoder.decode(SettingsDocument.self, from: migratedData)
        } catch {
            throw SettingsDocumentError.invalidFile
        }
        try validate(document)
        return document
    }

    private static func migrateVersion1To2(_ root: inout [String: Any]) {
        root["version"] = SettingsDocument.currentVersion
        guard var settings = root["settings"] as? [String: Any],
              var engine = settings["engine"] as? [String: Any]
        else { return }
        if let seconds = (engine["maximum_recording_seconds"] as? NSNumber)?.doubleValue,
           seconds == SettingsDocument.Engine.legacyMaximumRecordingSeconds {
            engine["maximum_recording_seconds"] =
                SettingsDocument.Engine.defaultMaximumRecordingSeconds
        }
        settings["engine"] = engine
        root["settings"] = settings
    }

    static func encode(_ document: SettingsDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(document)
        data.append(0x0A)
        return data
    }

    static func validate(_ document: SettingsDocument) throws {
        guard document.format == SettingsDocument.formatIdentifier,
              document.version == SettingsDocument.currentVersion
        else { throw SettingsDocumentError.invalidFile }

        let value = document.settings
        guard ["system", "light", "dark"].contains(value.general.appearance) else {
            throw SettingsDocumentError.invalidValue("appearance")
        }
        guard value.general.soundVolume.isFinite,
              (0...100).contains(value.general.soundVolume) else {
            throw SettingsDocumentError.invalidValue("sound volume")
        }

        if let origin = value.hud.customOrigin {
            guard origin.x.isFinite, origin.y.isFinite,
                  (0...1).contains(origin.x), (0...1).contains(origin.y) else {
                throw SettingsDocumentError.invalidValue("custom HUD position")
            }
        }

        guard isPrintableNonempty(value.dictation.language, maximumLength: 32) else {
            throw SettingsDocumentError.invalidValue("dictation language")
        }
        guard ["english", "multilingual"].contains(value.models.languageScope) else {
            throw SettingsDocumentError.invalidValue("model language scope")
        }
        guard KeyboardLanguageRouting.valid(value.models.keyboardRoutes) else {
            throw SettingsDocumentError.invalidValue("keyboard language rules")
        }
        guard value.engine.cleanupIdleMinutes.isFinite,
              (1...120).contains(value.engine.cleanupIdleMinutes) else {
            throw SettingsDocumentError.invalidValue("idle memory delay")
        }
        guard (1...1_000).contains(value.dictation.typingWordsPerMinute) else {
            throw SettingsDocumentError.invalidValue("typing speed")
        }
        guard value.dictation.typingFallbackApps.count <= 256,
              value.dictation.typingFallbackApps.allSatisfy({
                  isPrintableNonempty($0, maximumLength: 512)
              }) else {
            throw SettingsDocumentError.invalidValue("typing fallback apps")
        }
        guard value.dictation.autoSendBlockedApps.count <= 256,
              value.dictation.autoSendBlockedApps.allSatisfy({
                  isPrintableNonempty($0, maximumLength: 512)
              }) else {
            throw SettingsDocumentError.invalidValue("auto-send blocked apps")
        }

        guard isPrintableNonempty(value.models.speech, maximumLength: 512) else {
            throw SettingsDocumentError.invalidValue("speech model")
        }
        guard isPrintableNonempty(value.engine.defaultMode, maximumLength: ModeRecipeDocument.maximumNameCharacters) else {
            throw SettingsDocumentError.invalidValue("default mode")
        }
        guard value.engine.maximumRecordingSeconds.isFinite,
              value.engine.maximumRecordingSeconds > 0,
              value.engine.maximumRecordingSeconds <= 86_400 else {
            throw SettingsDocumentError.invalidValue("maximum recording time")
        }
        guard value.engine.audioRetentionDays.isFinite,
              value.engine.audioRetentionDays > 0,
              value.engine.audioRetentionDays <= 36_500 else {
            throw SettingsDocumentError.invalidValue("audio retention")
        }
        guard value.engine.audioMaximumMegabytes.isFinite,
              value.engine.audioMaximumMegabytes >= 0,
              value.engine.audioMaximumMegabytes <= 1_048_576 else {
            throw SettingsDocumentError.invalidValue("audio storage cap")
        }

        guard (1...365).contains(value.meetings.audioRetentionDays) else {
            throw SettingsDocumentError.invalidValue("meeting audio retention")
        }
        guard value.meetings.notesPrompt.unicodeScalars.count
            <= SettingsDocument.Meetings.notesPromptMaximumLength else {
            throw SettingsDocumentError.invalidValue("meeting notes prompt")
        }
        guard value.shortcuts.dictation.isValidSettingsHotkey,
              value.shortcuts.editSelection.isValidSettingsHotkey,
              value.shortcuts.proofreadSelection.isValidSettingsHotkey,
              value.shortcuts.streamTyping.isValidSettingsHotkey,
              value.shortcuts.action.isValidSettingsHotkey,
              value.shortcuts.dictateAndSend.isValidSettingsHotkey,
              value.shortcuts.sendWhileRecording.isValidSettingsHotkey else {
            throw SettingsDocumentError.invalidValue("keyboard shortcuts")
        }
        // Every binding must differ. The monitor resolves a collision by
        // first-match, so a duplicate binding is not an error the user would
        // ever see — it is a shortcut that silently does something else.
        var bindings = [value.shortcuts.dictation, value.shortcuts.editSelection,
                        value.shortcuts.proofreadSelection,
                        value.shortcuts.streamTyping, value.shortcuts.action,
                        value.shortcuts.dictateAndSend]
        if value.shortcuts.secondDictationEnabled {
            guard value.shortcuts.secondDictation.isValidSettingsHotkey else {
                throw SettingsDocumentError.invalidValue("second dictation shortcut")
            }
            bindings.append(value.shortcuts.secondDictation)
        }
        for (index, binding) in bindings.enumerated()
        where bindings[(index + 1)...].contains(binding) {
            throw SettingsDocumentError.invalidValue("keyboard shortcuts")
        }
    }

    private static func isPrintableNonempty(_ value: String, maximumLength: Int) -> Bool {
        !value.isEmpty && value.count <= maximumLength
            && value.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
            }
    }
}

/// Key synthesized right after pasting when Dictate & Send completes.
enum AutoSendKey: String, Codable, CaseIterable, Identifiable {
    case returnKey = "return"
    case commandReturn = "command_return"
    var id: Self { self }
    var title: String {
        switch self {
        case .returnKey: return "↩ Return"
        case .commandReturn: return "⌘↩ Cmd+Return"
        }
    }
    var cgFlags: CGEventFlags {
        switch self {
        case .returnKey: return []
        case .commandReturn: return .maskCommand
        }
    }
}

/// Delivery is frozen for each take; old settings keep the existing clipboard behavior.
enum DictationDelivery: String, Codable, CaseIterable, Identifiable {
    case pasteAndKeep = "paste_keep"
    case pasteAndRestore = "paste_restore"
    case copyOnly = "copy_only"
    var id: Self { self }
    var title: String {
        switch self {
        case .pasteAndKeep: return "Paste and keep on clipboard"
        case .pasteAndRestore: return "Paste and restore clipboard"
        case .copyOnly: return "Copy only"
        }
    }
}

/// What Velora does to background media while foreground dictation owns the mic.
enum SoundWhileRecording: String, Codable, CaseIterable, Identifiable {
    case muffle = "muffle"
    case lower = "lower"
    case pause = "pause"
    case mute = "mute"
    case keepPlaying = "keep_playing"

    var id: Self { self }

    static var supportsMuffle: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    static var availableCases: [SoundWhileRecording] {
        supportsMuffle ? allCases : allCases.filter { $0 != .muffle }
    }

    var title: String {
        switch self {
        case .muffle: return "Muffle"
        case .lower: return "Lower"
        case .pause: return "Pause"
        case .mute: return "Mute"
        case .keepPlaying: return "Keep Playing"
        }
    }

    var subtitle: String {
        switch self {
        case .muffle:
            return "Keeps just the beat and bass under your voice. Falls back to Lower on shared Bluetooth headsets or without System Audio Recording."
        case .lower:
            return "Lowers system volume while recording, then restores it."
        case .pause:
            return "Pauses Music or Spotify while recording, then resumes playback."
        case .mute:
            return "Mutes system output while recording, then unmutes it."
        case .keepPlaying:
            return "Leaves background audio untouched while recording."
        }
    }
}
