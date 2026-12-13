import AppKit
import Combine
import Foundation
import ServiceManagement

/// Notifications for settings changes that other components react to live.
extension Notification.Name {
    /// Hotkey choice changed — the hotkey monitor re-reads its config.
    static let veloraHotkeyChanged = Notification.Name("VeloraHotkeyChanged")
    /// Accessibility flipped from denied to granted (onboarding live-poll) —
    /// the hotkey monitor reinstalls so a pre-grant dead event tap comes back
    /// without an app relaunch.
    static let veloraAccessibilityGranted = Notification.Name("VeloraAccessibilityGranted")
    /// Local-agent capability changed. Disabling it is also an immediate
    /// revocation signal for any pending consent or active agent-owned job.
    static let veloraLocalAgentAccessChanged = Notification.Name(
        "VeloraLocalAgentAccessChanged")
}

/// A model the running engine advertises via the `status` reply. Drives the
/// dynamic STT picker (new engine models appear without an app update) and the
/// History reprocess menu.
struct EngineModel: Identifiable, Equatable {
    let id: String
    /// Short title from the engine ("Qwen3-ASR"); empty from engines
    /// older than the `name` field.
    let name: String
    /// "stt" | "cleanup"
    let kind: String
    let backend: String
    let size: String
    let description: String

    /// Short human label: the engine's name, else the app's own catalog
    /// name (an older engine copy on disk sends none), else the repo
    /// basename. Never the description, which is a sentence ("Fast, and
    /// understands…").
    var displayName: String {
        if !name.isEmpty {
            return name
        }
        if let local = STTModel.all.first(where: { $0.id == id }) {
            return local.displayName
        }
        return id.split(separator: "/").last.map(String.init) ?? id
    }

    /// Decodes the array under `status.models`; tolerates missing/typed fields.
    static func parse(_ raw: Any?) -> [EngineModel] {
        guard let array = raw as? [[String: Any]] else { return [] }
        return array.compactMap { dict in
            guard let id = dict["id"] as? String else { return nil }
            let size: String
            if let s = dict["size"] as? String { size = s }
            else if let n = dict["size"] as? NSNumber { size = "\(n) GB" }
            else { size = "" }
            return EngineModel(
                id: id,
                name: dict["name"] as? String ?? "",
                kind: dict["kind"] as? String ?? "stt",
                backend: dict["backend"] as? String ?? "",
                size: size,
                description: dict["description"] as? String ?? "")
        }
    }
}

/// The one "Show pill" choice in Settings › General, stored as the two
/// older keys so existing settings files keep their meaning:
///
///     hud.visible  hud.alwaysVisible  →  choice
///     false        either                Never
///     true         true                  Always
///     true         false                 While dictating
///
/// Never leaves `alwaysVisible` alone, so the menubar's "Show Pill" brings
/// the pill back the way it was.
enum PillVisibility: CaseIterable, Identifiable {
    case always, whileDictating, never

    init(visible: Bool, alwaysVisible: Bool) {
        if !visible {
            self = .never
        } else if alwaysVisible {
            self = .always
        } else {
            self = .whileDictating
        }
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .always: return "Always"
        case .whileDictating: return "While Dictating"
        case .never: return "Never"
        }
    }

    /// The `hud.visible` value this choice stores.
    var visible: Bool { self != .never }

    /// The `hud.alwaysVisible` value this choice stores; Never keeps `current`.
    func alwaysVisible(keeping current: Bool) -> Bool {
        switch self {
        case .always: return true
        case .whileDictating: return false
        case .never: return current
        }
    }
}

/// The engine's report on the LFM3 trial switch (`experimental_native_cleanup`).
/// Read-only since LFM3 Fast became an ordinary writing model selected with
/// `set_model`: an install that turned the trial on still runs LFM3, and
/// Settings shows it as LFM3 Fast. Engines without the fields leave it off.
struct LegacyNativeCleanupStatus: Equatable {
    private(set) var enabled = false
    private(set) var switching = false
    private(set) var error: String?

    mutating func apply(_ payload: [String: Any]) {
        guard let enabled = payload["native_cleanup_enabled"] as? Bool,
              let switching = payload["native_cleanup_switching"] as? Bool else { return }
        self.enabled = enabled
        self.switching = switching
        error = (payload["native_cleanup_error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A switch in flight cannot finish without its engine; the next status
    /// reply reports the choice that stuck.
    mutating func disconnect() {
        switching = false
    }
}

/// Observable bridge between the SwiftUI settings/onboarding UI and
/// `AppConfig` + the engine. Writing a property persists it and, where
/// relevant, pushes `reload_config` / `set_model` to the engine.
final class SettingsModel: ObservableObject {
    private let config = AppConfig.shared
    private weak var supervisor: EngineSupervisor?
    let downloads: DownloadState
    private var downloadObserver: AnyCancellable?
    @Published private(set) var cleanupLoaded = false

    private var statusObserver: NSObjectProtocol?
    private var engineStateObserver: NSObjectProtocol?
    private var hudPrefsObserver: NSObjectProtocol?
    private var mufflePermissionObserver: NSObjectProtocol?
    private var updateStateObserver: NSObjectProtocol?
    private var updateCheckObserver: NSObjectProtocol?
    let dictionary: DictionaryRepository
    let dictionarySync: ICloudDictionarySync
    private var dictionaryRowsObserver: AnyCancellable?
    private var dictionarySyncObserver: AnyCancellable?

    @Published var dictionaryRows: [DictionaryRow] = []
    @Published var dictionarySyncStatus: DictionarySyncStatus = .idle

    func addDictionaryEntry(writeAs: String, heardAs: String?) throws {
        _ = try dictionary.add(writeAs: writeAs, heardAs: heardAs)
    }

    func updateDictionaryEntry(
        _ row: DictionaryRow,
        writeAs: String,
        heardAs: String?
    ) throws {
        try dictionary.update(id: row.id, writeAs: writeAs, heardAs: heardAs)
    }

    func promoteLearnedEntry(
        _ row: DictionaryRow,
        writeAs: String,
        heardAs: String
    ) throws {
        try dictionary.promoteLearned(
            id: row.id, writeAs: writeAs, heardAs: heardAs)
    }

    func removeDictionaryEntry(_ row: DictionaryRow) throws {
        try dictionary.remove(id: row.id)
    }

    func clearDictionaryEntries(_ source: DictionarySource) throws {
        switch source {
        case .added: try dictionary.clear(.manual)
        case .learned: try dictionary.clear(.learned)
        case .automatic: try dictionary.clear(.auto)
        }
    }

    func retryDictionarySync() { dictionarySync.syncNow() }

    func resolveDictionaryAccountChange(_ decision: DictionaryAccountDecision) {
        dictionarySync.resolveAccountChange(decision)
    }

    var dictionaryFolderIsAvailable: Bool { dictionarySync.folderURL != nil }

    func openDictionaryFolder() {
        guard let folder = dictionarySync.folderURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// One-line outcome of the last dictionary import/export, shown inline.
    @Published var dictionaryTransferResult: String?

    /// One-line outcome of the last full settings import/export.
    @Published var settingsTransferResult: String?

    func exportSettings() {
        settingsTransferResult = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "velora-settings.json"
        panel.title = L10n.text("Export Velora Settings")
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try self.config.exportSettingsData().write(to: url, options: .atomic)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: url.path)
                self.settingsTransferResult = L10n.text("Settings exported")
            } catch {
                self.settingsTransferResult = L10n.format("Export failed: %@", error.localizedDescription)
            }
        }
    }

    func importSettings() {
        settingsTransferResult = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.title = L10n.text("Import Velora Settings")
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let imported = try AppConfig.portableSettings(from: Data(contentsOf: url))
                let confirmation = NSAlert()
                confirmation.messageText = L10n.text("Replace your Velora settings?")
                var details =
                    "This changes preferences, shortcuts, and the selected speech model. "
                    + "History, dictionary, modes, permissions, microphone choice, "
                    + "Calendar access, and local-agent access stay unchanged."
                if imported.models.speech != self.sttModel {
                    details += " The selected speech model may need a large download on this Mac."
                }
                let currentEngine = self.config.portableEngineSettings
                if imported.engine.audioRetentionDays < currentEngine.audioRetentionDays {
                    details += " Dictation recordings older than \(Int(imported.engine.audioRetentionDays)) days will be removed during cleanup."
                }
                let importedCap = imported.engine.audioMaximumMegabytes
                let currentCap = currentEngine.audioMaximumMegabytes
                if importedCap > 0, currentCap == 0 || importedCap < currentCap {
                    details += " Dictation recordings beyond \(Int(importedCap)) MB total will be removed during cleanup."
                }
                if imported.meetings.audioRetentionDays < self.meetingAudioRetentionDays {
                    details += " Meeting audio older than \(imported.meetings.audioRetentionDays) days will be removed."
                }
                confirmation.informativeText = details
                confirmation.addButton(withTitle: L10n.text("Import"))
                confirmation.addButton(withTitle: L10n.text("Cancel"))
                guard confirmation.runModal() == .alertFirstButtonReturn else { return }

                try self.importSettings(imported)
            } catch {
                self.settingsTransferResult = L10n.format("Import failed: %@", error.localizedDescription)
            }
        }
    }

    // Internal transaction entry lets the panel and isolated selftests exercise the same commit path.
    func importSettings(_ imported: SettingsDocument.PortableSettings) throws {
        // Reject before disk/UI mutation if a changed speech model cannot enter the selection transaction.
        guard imported.models.speech == sttModel || downloads.isCurrent else {
            throw ImportFailure.speechUnavailable
        }

        var durable = imported
        durable.models.speech = sttModel
        try config.applyPortableSettings(durable)
        applyImportedSettings(imported)
        settingsTransferResult = L10n.text("Settings imported")
    }

    private enum ImportFailure: LocalizedError {
        case speechUnavailable

        var errorDescription: String? {
            "Speech model selection is unavailable. Reconnect and wait for current model status, then import again."
        }
    }

    /// Exports the personal dictionary (corrections + vocabulary) to a JSON
    /// file the user picks — Superwhisper can't move vocab between Macs;
    /// Velora can.
    func exportDictionary() {
        dictionaryTransferResult = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "velora-dictionary.json"
        panel.title = L10n.text("Export Dictionary")
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let data = try self.dictionary.exportData()
                try data.write(to: url)
                self.dictionaryTransferResult = "Exported \(self.dictionary.rows.count) active entries"
            } catch {
                self.dictionaryTransferResult = L10n.format("Export failed: %@", error.localizedDescription)
            }
        }
    }

    /// Imports active entries additively. Existing local entries win and an
    /// imported clear/tombstone can never remove data from this Mac.
    func importDictionary() {
        dictionaryTransferResult = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.title = L10n.text("Import Dictionary")
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let result = try self.dictionary.importData(Data(contentsOf: url))
                if result.added == 0 {
                    self.dictionaryTransferResult = "No new entries. Kept \(result.keptExisting) existing"
                } else if result.keptExisting == 0 {
                    self.dictionaryTransferResult = "Imported \(result.added) entries"
                } else {
                    self.dictionaryTransferResult = "Imported \(result.added), kept \(result.keptExisting) existing"
                }
            } catch {
                self.dictionaryTransferResult = L10n.format("Import failed: %@", error.localizedDescription)
            }
        }
    }

    /// Models advertised by the running engine (from the `status` reply). Empty
    /// until the first reply arrives; the UI falls back to the static catalog.
    @Published var engineModels: [EngineModel] = []
    /// Retention window for archived clips, reported by the engine (days).
    @Published var audioRetentionDays: Double = 180

    /// The active cleanup model (from the `status` reply). Empty until the
    /// first status lands. The recommendation is `CleanupModel.recommendedFastID`
    /// on every Mac, so the engine's RAM-tier suggestion is not mirrored.
    @Published var cleanupModel: String = ""
    @Published private(set) var legacyNativeCleanup = LegacyNativeCleanupStatus()
    /// Set only while `selectWritingModel` turns Smart Writing on, so the
    /// `cleanupEnabled` observer acquires that model, not the saved one.
    private var cleanupModelOnEnable: String?
    @Published private(set) var storageRevision = 0
    @Published private(set) var storageError: String?

    func removeModelCopies(_ id: String) {
        storageError = nil
        supervisor?.send(["cmd": "remove_model", "model": id])
    }

    /// STT models the engine offers, in advertised order.
    var sttEngineModels: [EngineModel] { engineModels.filter { $0.kind == "stt" } }

    var speechRecommendation: String {
        recommendedSTTModel ?? STTModel.recommended(
            languageScope: languageScope,
            ramGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
    }
    /// Cleanup/formatting LLMs the engine offers, smallest first.
    var cleanupEngineModels: [EngineModel] { engineModels.filter { $0.kind == "cleanup" } }

    /// Reads the engine-owned `cleanup_model` straight from config.json (used to
    /// seed the picker/guard before the engine's status reply arrives).
    private static func cleanupModelFromDisk() -> String? {
        guard let data = try? Data(contentsOf: AppConfig.configFileURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["cleanup_model"] as? String, !id.isEmpty
        else { return nil }
        return id
    }

    /// The Smart Writing answer live state reads as (Settings › Models).
    var smartWritingChoice: SmartWritingChoice {
        SmartWritingChoice(
            cleanupEnabled: cleanupEnabled, cleanupModel: cleanupModel,
            legacyNativeCleanup: legacyNativeCleanup.enabled)
    }

    /// Whether `id` is the writing model serving dictation now. LFM3 run
    /// through the trial switch counts as LFM3 Fast.
    func isActiveWritingModel(_ id: String) -> Bool {
        guard cleanupEnabled else { return false }
        if legacyNativeCleanup.enabled { return id == CleanupModel.recommendedFastID }
        return id == cleanupModel
    }

    /// Off clears `cleanup_enabled`; Fast and Max Accuracy select their model.
    func selectSmartWriting(
        _ choice: SmartWritingChoice,
        ramGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    ) {
        guard let id = choice.cleanupModelID(ramGB: ramGB) else {
            cleanupEnabled = false
            return
        }
        selectWritingModel(id)
    }

    /// Switches the writing model, turning Smart Writing on if it was off.
    /// The engine downloads on demand and persists the choice once live.
    func selectWritingModel(_ id: String) {
        guard !id.isEmpty else { return }
        guard cleanupEnabled else {
            cleanupModelOnEnable = id
            cleanupEnabled = true
            cleanupModelOnEnable = nil
            return
        }
        if isActiveWritingModel(id) {
            // Picking the serving row again while another loads means "keep this one".
            if downloads.pending[.cleanup] != nil { cancelPendingSelection(.cleanup) }
            return
        }
        downloads.select(model: id, kind: .cleanup)
    }

    /// The writing model serving dictation now; empty when Smart Writing is
    /// off or the engine has not named one yet.
    var activeWritingModelID: String {
        guard cleanupEnabled else { return "" }
        return legacyNativeCleanup.enabled ? CleanupModel.recommendedFastID : cleanupModel
    }

    /// The model serving `kind`, which a cancelled switch reverts to.
    func activeModelID(_ kind: DownloadKind) -> String {
        kind == .stt ? sttModel : activeWritingModelID
    }

    /// Whether a Cancel can abandon the `kind` switch in flight: there must
    /// be a different model serving to fall back on.
    func canCancelPendingSelection(_ kind: DownloadKind) -> Bool {
        guard let target = downloads.pending[kind] else { return false }
        let active = activeModelID(kind)
        return !active.isEmpty && active != target
    }

    /// Abandons the `kind` switch in flight. The serving model stays live
    /// throughout, so dictation never notices.
    func cancelPendingSelection(_ kind: DownloadKind) {
        downloads.cancelSelection(kind, revertTo: activeModelID(kind))
    }

    /// Applies the "Faster local models are ready" answer: each choice goes
    /// through the same `set_model` path as a Models-page click, so the page
    /// shows the instant checkmark and inline progress for both.
    func applyModelUpgrade(speech: String?, writing: String?) {
        if let speech, !speech.isEmpty, speech != sttModel { setSpeechModel(speech) }
        if let writing, !writing.isEmpty { selectWritingModel(writing) }
    }

    init(
        supervisor: EngineSupervisor?,
        dictionary: DictionaryRepository,
        dictionarySync: ICloudDictionarySync
    ) {
        self.supervisor = supervisor
        downloads = supervisor?.downloads ?? DownloadState()
        self.dictionary = dictionary
        self.dictionarySync = dictionarySync
        dictionaryRows = dictionary.rows
        dictionarySyncStatus = dictionarySync.status
        launchAtLogin = Self.launchAtLoginEnabled
        hotkey = config.hotkey
        editHotkey = config.editHotkey
        proofreadHotkey = config.proofreadHotkey
        proofreadEnabled = config.proofreadEnabled
        streamTypingHotkey = config.streamTypingHotkey
        streamTypingEnabled = config.streamTypingEnabled
        dictateAndSendHotkey = config.dictateAndSendHotkey
        dictateAndSendEnabled = config.dictateAndSendEnabled
        sendWhileRecordingHotkey = config.sendWhileRecordingHotkey
        sendWhileRecordingEnabled = config.sendWhileRecordingEnabled
        autoSendKey = config.autoSendKey
        actionHotkey = config.actionHotkey
        actionsEnabled = config.actionsEnabled
        backgroundActions = config.backgroundActions
        actionShellAccess = config.actionShellAccess
        actionBrainBackend = config.actionBrainBackend
        voiceEdit = config.voiceEdit
        secondDictationHotkey = config.secondDictationHotkey
        secondDictationEnabled = config.secondDictationEnabled
        hotkeyMode = config.hotkeyMode
        inputDeviceUID = config.inputDeviceUID
        soundsEnabled = config.soundsEnabled
        soundVolume = config.soundVolume
        soundSet = config.soundSet
        interfaceLanguage = config.interfaceLanguage
        hudPosition = config.hudPosition
        hudAlwaysVisible = config.hudAlwaysVisible
        hudVisible = config.hudVisible
        appearance = config.appearance
        dictationDelivery = config.dictationDelivery
        removeHesitations = config.removeHesitations
        showLiveWords = config.showLiveWords
        language = config.language
        cleanupEnabled = config.cleanupEnabled
        languageScope = config.languageScope
        followKeyboardLanguage = config.followKeyboardLanguage
        keyboardSpeechRoutes = config.keyboardSpeechRoutes
        cleanupMemoryPolicy = config.cleanupMemoryPolicy
        cleanupIdleMinutes = config.cleanupIdleMinutes
        soundWhileRecording = config.soundWhileRecording
        autoPunctuation = config.autoPunctuation
        romanizeOutput = config.romanizeOutput
        learnFromEdits = config.learnFromEdits
        voiceCommands = config.voiceCommands
        vocabMining = config.vocabMining
        smartTerminal = config.smartTerminal
        sttModel = config.sttModel
        saveAudio = config.saveAudio
        typingWPM = config.typingWPM
        localAgentAccess = config.localAgentAccess
        updateChecks = config.updateChecks
        autoInstallUpdates = config.autoInstallUpdates
        updateState = UpdateInstaller.shared.state
        updateInstallsWhenReady = UpdateInstaller.shared.installsWhenReady
        updateWaitingFor = UpdateInstaller.shared.waitingFor
        availableUpdate = UpdateChecker.shared.available
        meetingSuggestions = config.meetingSuggestions
        meetingCalendar = config.meetingCalendar
        meetingAudioRetentionDays = config.meetingAudioRetentionDays
        meetingDiarization = config.meetingDiarization
        meetingNotesPrompt = config.meetingNotesPrompt
        // Seed the active cleanup model from config.json so the model-cache
        // "in use" delete-guard holds even before the engine's status reply
        // lands (the engine owns this key; status refreshes it).
        cleanupModel = config.cleanupModel ?? Self.cleanupModelFromDisk() ?? ""
        config.launchAtLogin = launchAtLogin

        statusObserver = NotificationCenter.default.addObserver(
            forName: .veloraEngineStatus, object: nil, queue: .main
        ) { [weak self] note in
            self?.applyStatus(note.userInfo?["payload"] as? [String: Any])
        }
        if let supervisor {
            engineStateObserver = NotificationCenter.default.addObserver(
                forName: .veloraEngineStateChanged, object: supervisor, queue: .main
            ) { [weak self] _ in
                guard let self, let supervisor = self.supervisor else { return }
                switch supervisor.state {
                case .stopped, .launching, .degraded:
                    self.legacyNativeCleanup.disconnect()
                case .ready:
                    self.requestStatus()
                case .connecting:
                    break
                }
            }
        }
        // A position change made from the HUD's context menu (or a drag that
        // flips it to Custom) must reflect in an open Settings window.
        hudPrefsObserver = NotificationCenter.default.addObserver(
            forName: .veloraHUDPrefsChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.syncingHUDPrefs = true
            if self.hudPosition != self.config.hudPosition {
                self.hudPosition = self.config.hudPosition
            }
            if self.hudAlwaysVisible != self.config.hudAlwaysVisible {
                self.hudAlwaysVisible = self.config.hudAlwaysVisible
            }
            if self.hudVisible != self.config.hudVisible {
                self.hudVisible = self.config.hudVisible
            }
            if self.inputDeviceUID != self.config.inputDeviceUID {
                self.inputDeviceUID = self.config.inputDeviceUID
            }
            self.syncingHUDPrefs = false
        }
        mufflePermissionObserver = NotificationCenter.default.addObserver(
            forName: .veloraMufflePermissionStateChanged, object: nil, queue: .main
        ) { [weak self] note in
            if let needs = note.userInfo?["needsPermission"] as? Bool {
                self?.muffleNeedsSystemAudioPermission = needs
            }
        }
        // Consume the emitted array: @Published fires during willSet, when
        // dictionary.rows still holds the previous value.
        dictionaryRowsObserver = dictionary.$rows.sink { [weak self] rows in
            self?.dictionaryRows = rows
        }
        dictionarySyncObserver = dictionarySync.$status.sink { [weak self] status in
            self?.dictionarySyncStatus = status
        }
        updateStateObserver = NotificationCenter.default.addObserver(
            forName: .veloraUpdateStateChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.updateState = UpdateInstaller.shared.state
            self.updateInstallsWhenReady = UpdateInstaller.shared.installsWhenReady
            self.updateWaitingFor = UpdateInstaller.shared.waitingFor
            let available = UpdateChecker.shared.available
            self.availableUpdate = available
            // Installer transitions can arrive after the check notification.
            // Never let an actionable update inherit an older "up to date"
            // caption, regardless of notification ordering.
            if available != nil {
                self.updateCheckStatus = Self.statusAfterSuccessfulUpdateCheck(
                    availableUpdate: available,
                    currentVersion: VeloraAppInfo.shortVersion)
            }
        }
        updateCheckObserver = NotificationCenter.default.addObserver(
            forName: .veloraUpdateCheckCompleted, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let available = UpdateChecker.shared.available
            self.availableUpdate = available
            self.updateCheckStatus = Self.statusAfterSuccessfulUpdateCheck(
                availableUpdate: available,
                currentVersion: VeloraAppInfo.shortVersion)
        }
        downloadObserver = downloads.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.reconcileDownloads() }
        }
        requestStatus()
    }

    // Persist only live adoption, never the requested picker value.
    private func reconcileDownloads() {
        objectWillChange.send()
        cleanupLoaded = downloads.writingReady
        guard downloads.isCurrent else { return }
        for item in downloads.downloads where item.state == .ready && item.model == item.activeModel {
            adoptModel(item.model, kind: item.kind)
        }
    }

    // Persistence never settles selection: cached/local reconciliation is not an engine acknowledgement.
    private func adoptModel(_ model: String, kind: DownloadKind) {
        if kind == .cleanup {
            if cleanupModel != model || config.cleanupModel != model {
                cleanupModel = model
                config.cleanupModel = model
            }
            return
        }
        syncingFromEngine = true
        sttModel = model
        syncingFromEngine = false
    }

    func setSpeechModel(_ id: String) {
        if id == sttModel {
            // Re-picking the serving model while another downloads cancels that switch.
            if downloads.pending[.stt] != nil { cancelPendingSelection(.stt) }
            return
        }
        downloads.select(model: id, kind: .stt)
    }

    deinit {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        if let engineStateObserver { NotificationCenter.default.removeObserver(engineStateObserver) }
        if let hudPrefsObserver { NotificationCenter.default.removeObserver(hudPrefsObserver) }
        if let mufflePermissionObserver { NotificationCenter.default.removeObserver(mufflePermissionObserver) }
        if let updateStateObserver { NotificationCenter.default.removeObserver(updateStateObserver) }
        if let updateCheckObserver { NotificationCenter.default.removeObserver(updateCheckObserver) }
    }

    /// Asks the engine for its current status (models, retention, …). Cheap;
    /// safe to call whenever a settings surface appears.
    func requestStatus() {
        supervisor?.send(["cmd": "status"])
        supervisor?.send(["cmd": "download_status"])
    }

    /// Refreshes every live setting surface after the validated document has
    /// been committed. Persistence observers are suppressed, then the few
    /// required runtime effects are applied once.
    private func applyImportedSettings(_ imported: SettingsDocument.PortableSettings) {
        let previousSTTModel = sttModel
        applyingImportedSettings = true
        appearance = imported.general.appearance
        soundsEnabled = imported.general.soundsEnabled
        soundVolume = imported.general.soundVolume
        soundSet = imported.general.soundSet
        interfaceLanguage = imported.general.interfaceLanguage
        hudPosition = imported.hud.position
        hudAlwaysVisible = imported.hud.alwaysVisible
        hudVisible = imported.hud.visible

        hotkey = imported.shortcuts.dictation
        editHotkey = imported.shortcuts.editSelection
        proofreadHotkey = imported.shortcuts.proofreadSelection
        proofreadEnabled = imported.shortcuts.proofreadEnabled
        streamTypingHotkey = imported.shortcuts.streamTyping
        streamTypingEnabled = imported.shortcuts.streamTypingEnabled
        dictateAndSendHotkey = imported.shortcuts.dictateAndSend
        dictateAndSendEnabled = imported.shortcuts.dictateAndSendEnabled
        sendWhileRecordingHotkey = imported.shortcuts.sendWhileRecording
        sendWhileRecordingEnabled = imported.shortcuts.sendWhileRecordingEnabled
        autoSendKey = imported.dictation.autoSendKey
        actionHotkey = imported.shortcuts.action
        actionsEnabled = imported.shortcuts.actionsEnabled
        backgroundActions = imported.shortcuts.backgroundActions
        actionShellAccess = imported.shortcuts.actionShellAccess
        actionBrainBackend = imported.shortcuts.actionBrainBackend
        voiceEdit = imported.shortcuts.voiceEdit
        secondDictationHotkey = imported.shortcuts.secondDictation
        secondDictationEnabled = imported.shortcuts.secondDictationEnabled
        hotkeyMode = imported.shortcuts.behavior

        dictationDelivery = imported.dictation.delivery
        removeHesitations = imported.dictation.removeHesitations
        showLiveWords = imported.dictation.showLiveWords
        language = imported.dictation.language
        cleanupEnabled = imported.engine.cleanupEnabled
        autoPunctuation = imported.dictation.autoPunctuation
        saveAudio = imported.dictation.saveAudio
        soundWhileRecording = imported.dictation.soundWhileRecording
        languageScope = imported.models.languageScope
        followKeyboardLanguage = imported.models.followKeyboardLanguage
        keyboardSpeechRoutes = imported.models.keyboardRoutes
        cleanupMemoryPolicy = imported.engine.memoryPolicy
        cleanupIdleMinutes = imported.engine.cleanupIdleMinutes
        romanizeOutput = imported.dictation.romanizeOutput
        learnFromEdits = imported.dictation.learnFromEdits
        vocabMining = imported.dictation.vocabularyMining
        smartTerminal = imported.dictation.smartTerminal
        voiceCommands = imported.dictation.voiceCommands
        typingWPM = imported.dictation.typingWordsPerMinute
        audioRetentionDays = imported.engine.audioRetentionDays

        meetingSuggestions = imported.meetings.suggestions
        meetingAudioRetentionDays = imported.meetings.audioRetentionDays
        meetingDiarization = imported.meetings.diarization
        meetingNotesPrompt = imported.meetings.notesPrompt
        updateChecks = imported.updates.checkAutomatically
        autoInstallUpdates = imported.updates.installAutomatically

        applyingImportedSettings = false

        // The custom HUD origin/edge and typing fallback list have no published
        // SettingsModel properties; AppConfig already owns their imported values.
        Self.applyAppearance(imported.general.appearance)
        InterfaceLocale.shared.refresh()
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
        NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        if imported.models.speech != previousSTTModel {
            downloads.select(model: imported.models.speech, kind: .stt)
        }
        supervisor?.send(["cmd": "reload_config"])
    }

    private func applyStatus(_ payload: [String: Any]?) {
        guard let payload else { return }
        legacyNativeCleanup.apply(payload)
        if payload.keys.contains("storage_error") {
            storageError = payload["storage_error"] as? String
            storageRevision += 1
        }
        let models = EngineModel.parse(payload["models"])
        if !models.isEmpty { engineModels = models }
        if let days = payload["audio_retention_days"] as? NSNumber {
            audioRetentionDays = days.doubleValue
        }
        if let loaded = payload["cleanup_loaded"] as? Bool { cleanupLoaded = loaded }
        if let active = payload["cleanup_model"] as? String, !active.isEmpty,
           payload["cleanup_loaded"] as? Bool == true {
            adoptModel(active, kind: .cleanup)
        }
        if let accepted = payload["accepted_model"] as? String,
           let kind = (payload["accepted_kind"] as? String).flatMap(DownloadKind.init(rawValue:)) {
            adoptModel(accepted, kind: kind)
        }
        if let rec = payload["recommended_stt_model"] as? String, !rec.isEmpty {
            recommendedSTTModel = rec
        }
        // The engine is the authority on the ACTIVE STT model: a set_model it
        // refused (busy dictating/reprocessing) must not leave the picker and
        // config claiming a switch that never happened (review finding). The
        // sync path skips the engine send but reconciles config.json too.
        if let stt = payload["stt_model"] as? String, !stt.isEmpty,
           payload["stt_ready"] as? Bool == true {
            adoptModel(stt, kind: .stt)
        }
    }

    /// True while adopting engine-reported state — property observers must
    /// not echo a `set_model` back for it.
    private var syncingFromEngine = false
    /// The import transaction already committed AppConfig in one write. This
    /// prevents published-property observers from writing it dozens more times
    /// or starting unrelated work such as an updater download.
    private var applyingImportedSettings = false

    // MARK: - General

    /// Guards the silent revert below: without it a failing revert re-enters
    /// didSet and ping-pongs register/unregister until stack overflow.
    private var revertingLaunchAtLogin = false

    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue, !revertingLaunchAtLogin else { return }
            do {
                if launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                config.launchAtLogin = launchAtLogin
            } catch {
                NSLog("Velora: launch-at-login toggle failed: \(error)")
                // Revert silently (fails for non-bundled dev binaries).
                revertingLaunchAtLogin = true
                launchAtLogin = oldValue
                revertingLaunchAtLogin = false
                config.launchAtLogin = oldValue
            }
        }
    }

    private static var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @Published var hudPosition: HUDPosition {
        didSet {
            guard !applyingImportedSettings, !syncingHUDPrefs,
                  hudPosition != oldValue else { return }
            config.hudPosition = hudPosition
            NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
        }
    }

    @Published var hudAlwaysVisible: Bool {
        didSet {
            guard !applyingImportedSettings, !syncingHUDPrefs,
                  hudAlwaysVisible != oldValue else { return }
            config.hudAlwaysVisible = hudAlwaysVisible
            NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
        }
    }

    /// "Show pill" (General › Pill, menubar checkbox, "Hide Pill" on the HUD).
    @Published var hudVisible: Bool {
        didSet {
            guard !applyingImportedSettings, !syncingHUDPrefs,
                  hudVisible != oldValue else { return }
            config.hudVisible = hudVisible
            NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
        }
    }

    /// True while adopting a change made from the HUD's own context menu —
    /// the didSet observers must not echo it back as another notification.
    private var syncingHUDPrefs = false

    @Published var appearance: String {
        didSet {
            guard !applyingImportedSettings else { return }
            config.appearance = appearance
            Self.applyAppearance(appearance)
        }
    }

    static func applyAppearance(_ value: String) {
        switch value {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    // MARK: - Dictation

    @Published var hotkeyMode: HotkeyMode {
        didSet {
            guard !applyingImportedSettings else { return }
            config.hotkeyMode = hotkeyMode
        }
    }

    /// Microphone UID to record from; nil follows the system default. Applied
    /// at the next capture start — no engine push needed.
    @Published var inputDeviceUID: String? {
        didSet {
            guard inputDeviceUID != oldValue else { return }
            config.inputDeviceUID = inputDeviceUID
        }
    }

    @Published var followKeyboardLanguage = false {
        didSet {
            guard !applyingImportedSettings else { return }
            config.followKeyboardLanguage = followKeyboardLanguage
            supervisor?.send(["cmd": "reload_config"])
        }
    }
    @Published var keyboardSpeechRoutes: [String: KeyboardSpeechRoute] = [:] {
        didSet {
            guard !applyingImportedSettings else { return }
            config.keyboardSpeechRoutes = keyboardSpeechRoutes
            supervisor?.send(["cmd": "reload_config"])
        }
    }
    @Published var cleanupMemoryPolicy: CleanupMemoryPolicy = .automatic {
        didSet {
            guard !applyingImportedSettings else { return }
            config.cleanupMemoryPolicy = cleanupMemoryPolicy
            supervisor?.send(["cmd": "reload_config"])
        }
    }
    @Published var cleanupIdleMinutes: Double = 5 {
        didSet {
            guard !applyingImportedSettings else { return }
            config.cleanupIdleMinutes = cleanupIdleMinutes
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var secondDictationHotkey: Hotkey = .f19 {
        didSet {
            guard !applyingImportedSettings else { return }
            config.secondDictationHotkey = secondDictationHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }
    @Published var secondDictationEnabled: Bool = false {
        didSet {
            guard !applyingImportedSettings else { return }
            config.secondDictationEnabled = secondDictationEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }
    var secondDictationConflict: Bool {
        secondDictationEnabled && ([hotkey, editHotkey, proofreadHotkey, streamTypingHotkey, actionHotkey, dictateAndSendHotkey]
            .contains(secondDictationHotkey))
    }

    @Published var dictationShortcutRestoreError: String?

    func restoreDictationShortcutDefaults() {
        do {
            let restored = try config.restoreDictationShortcutDefaults()
            applyingImportedSettings = true
            hotkey = restored.dictation
            secondDictationEnabled = restored.secondDictationEnabled
            secondDictationHotkey = restored.secondDictation
            hotkeyMode = restored.behavior
            applyingImportedSettings = false
            dictationShortcutRestoreError = nil
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        } catch {
            dictationShortcutRestoreError = error.localizedDescription
        }
    }

    @Published var dictationDelivery: DictationDelivery = .pasteAndKeep {
        didSet { if !applyingImportedSettings { config.dictationDelivery = dictationDelivery } }
    }
    @Published var removeHesitations: Bool = false {
        didSet {
            guard !applyingImportedSettings else { return }
            config.removeHesitations = removeHesitations
            supervisor?.send(["cmd": "reload_config"])
        }
    }
    @Published var showLiveWords: Bool = false {
        didSet { if !applyingImportedSettings { config.showLiveWords = showLiveWords } }
    }

    @Published var language: String {
        didSet {
            guard !applyingImportedSettings else { return }
            config.language = language
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var cleanupEnabled: Bool = true {
        didSet {
            guard !applyingImportedSettings, cleanupEnabled != oldValue else { return }
            config.cleanupEnabled = cleanupEnabled
            supervisor?.send(["cmd": "reload_config"])
            if cleanupEnabled {
                // Opting back into writing also acquires/loads its weights:
                // the model just chosen, else the saved one (LFM3 for a
                // trial-switch install), else the default.
                let saved = legacyNativeCleanup.enabled || config.legacyNativeCleanupEnabled
                    ? CleanupModel.recommendedFastID : config.cleanupModel
                downloads.select(
                    model: cleanupModelOnEnable ?? saved ?? CleanupModel.recommendedFastID,
                    kind: .cleanup)
            }
        }
    }

    @Published var autoPunctuation: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.autoPunctuation = autoPunctuation
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var romanizeOutput: Bool {
        didSet {
            guard !applyingImportedSettings, romanizeOutput != oldValue else { return }
            config.romanizeOutput = romanizeOutput
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var learnFromEdits: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.learnFromEdits = learnFromEdits
        }
    }

    @Published var voiceCommands: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.voiceCommands = voiceCommands
        }
    }

    /// Typing speed the "time saved" metrics compare against (Intelligence tab).
    @Published var typingWPM: Int {
        didSet {
            guard !applyingImportedSettings else { return }
            config.typingWPM = typingWPM
        }
    }

    @Published var localAgentAccess: Bool {
        didSet {
            guard localAgentAccess != oldValue else { return }
            config.localAgentAccess = localAgentAccess
            NotificationCenter.default.post(
                name: .veloraLocalAgentAccessChanged,
                object: localAgentAccess)
        }
    }

    // MARK: Agent integration (CLI on PATH + agent skill)

    @Published var cliInstallPath: String?
    @Published var agentSkillInstalled = false
    @Published var agentIntegrationError: String?

    func refreshAgentIntegration() {
        cliInstallPath = AgentIntegration.installedCLIPath()
        agentSkillInstalled = AgentIntegration.skillInstalled()
    }

    func installCLITool() {
        do {
            cliInstallPath = try AgentIntegration.installCLI()
            agentIntegrationError = nil
        } catch {
            agentIntegrationError = error.localizedDescription
        }
    }

    func installAgentSkill() {
        do {
            _ = try AgentIntegration.installSkill()
            agentSkillInstalled = true
            agentIntegrationError = nil
        } catch {
            agentIntegrationError = error.localizedDescription
        }
    }

    @Published var updateChecks: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.updateChecks = updateChecks
        }
    }

    @Published var autoInstallUpdates: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.autoInstallUpdates = autoInstallUpdates
            // Flipping the toggle on with an update already discovered should
            // act on it now, not wait for tomorrow's check.
            if autoInstallUpdates, let update = availableUpdate,
               UpdatePromptPolicy.allowsAutomaticInstall(
                    version: update.version,
                    skippedVersion: config.skippedUpdateVersion),
               UpdateInstaller.canInstallInPlace {
                UpdateInstaller.shared.begin(update)
            }
        }
    }

    /// Manual "Check Now" state for the General tab; nil = never ran.
    @Published var updateCheckStatus: String?

    /// Mirrors UpdateInstaller.shared.state / UpdateChecker.shared.available
    /// for the Updates section (kept fresh by the state-change observer).
    @Published var updateState: UpdateInstaller.State
    /// True once the user committed to an install on any surface.
    @Published var updateInstallsWhenReady: Bool
    /// What that committed install waits on; the caption names a mode
    /// whose edits hold it.
    @Published var updateWaitingFor: UpdateRelaunchSafety.Block?
    @Published var availableUpdate: UpdateChecker.Update?

    static func statusAfterSuccessfulUpdateCheck(
        availableUpdate: UpdateChecker.Update?,
        currentVersion: String
    ) -> String {
        if let availableUpdate {
            return "Velora \(availableUpdate.version) is available."
        }
        return "This is the latest version."
    }

    func checkForUpdatesNow() {
        updateCheckStatus = "Checking…"
        UpdateChecker.shared.check(origin: .manual) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .upToDate:
                self.availableUpdate = nil
                self.updateCheckStatus = Self.statusAfterSuccessfulUpdateCheck(
                    availableUpdate: nil,
                    currentVersion: VeloraAppInfo.shortVersion)
            case .updateAvailable(let update):
                self.availableUpdate = update
                self.updateCheckStatus = Self.statusAfterSuccessfulUpdateCheck(
                    availableUpdate: update,
                    currentVersion: VeloraAppInfo.shortVersion)
            case .failed(let reason):
                self.updateCheckStatus = reason
            }
            if outcome.shouldOpenUpdateWindow,
               case .updateAvailable(let update) = outcome {
                UpdateWindowController.shared.show(update)
            }
        }
    }

    /// Whether the Updates section can offer a one-click in-place install.
    var canInstallUpdateInPlace: Bool {
        availableUpdate?.asset != nil && UpdateInstaller.canInstallInPlace
    }

    func showUpdateWindow() {
        guard let update = availableUpdate else { return }
        UpdateWindowController.shared.show(update)
    }

    func installStagedUpdate() {
        UpdateInstaller.shared.installAndRelaunch()
    }

    func cancelUpdateDownload() {
        UpdateInstaller.shared.cancelDownload()
    }

    func openReleasesPage() {
        let url = availableUpdate?.page
            ?? URL(string: "https://github.com/\(UpdateChecker.repoSlug)/releases/latest")!
        NSWorkspace.shared.open(url)
    }

    func openReleaseHistory() {
        let url = URL(
            string: "https://github.com/\(UpdateChecker.repoSlug)/releases")!
        NSWorkspace.shared.open(url)
    }

    @Published var meetingSuggestions: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.meetingSuggestions = meetingSuggestions
        }
    }

    @Published var meetingCalendar: Bool {
        didSet { config.meetingCalendar = meetingCalendar }
    }

    @Published var meetingAudioRetentionDays: Int {
        didSet {
            guard !applyingImportedSettings else { return }
            config.meetingAudioRetentionDays = meetingAudioRetentionDays
        }
    }

    @Published var meetingDiarization: Bool {
        didSet {
            guard !applyingImportedSettings, meetingDiarization != oldValue else { return }
            config.meetingDiarization = meetingDiarization
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    /// Free text bound to a TextEditor — persisting settings.json on every
    /// keystroke would thrash the disk, so writes coalesce briefly.
    @Published var meetingNotesPrompt: String {
        didSet {
            guard !applyingImportedSettings, meetingNotesPrompt != oldValue else { return }
            let bounded = SettingsDocument.Meetings.boundedNotesPrompt(meetingNotesPrompt)
            if bounded != meetingNotesPrompt {
                meetingNotesPrompt = bounded
                return
            }
            notesPromptSaveWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.config.meetingNotesPrompt = self.meetingNotesPrompt
            }
            notesPromptSaveWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }
    private var notesPromptSaveWork: DispatchWorkItem?

    /// Flushes the coalesced prompt write immediately (window close, quit).
    func flushMeetingNotesPrompt() {
        guard let work = notesPromptSaveWork else { return }
        notesPromptSaveWork = nil
        work.cancel()
        config.meetingNotesPrompt = meetingNotesPrompt
    }

    @Published var vocabMining: Bool {
        didSet {
            guard !applyingImportedSettings, vocabMining != oldValue else { return }
            config.vocabMining = vocabMining
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var smartTerminal: Bool {
        didSet {
            guard !applyingImportedSettings, smartTerminal != oldValue else { return }
            config.smartTerminal = smartTerminal
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    @Published var soundsEnabled: Bool {
        didSet {
            guard !applyingImportedSettings else { return }
            config.soundsEnabled = soundsEnabled
        }
    }

    @Published var soundSet: SoundSet {
        didSet {
            guard !applyingImportedSettings else { return }
            config.soundSet = soundSet
        }
    }

    @Published var interfaceLanguage: InterfaceLanguage {
        didSet {
            guard !applyingImportedSettings else { return }
            config.interfaceLanguage = interfaceLanguage
            InterfaceLocale.shared.refresh()
        }
    }

    @Published var soundVolume: Double {
        didSet {
            guard !applyingImportedSettings else { return }
            config.soundVolume = soundVolume
        }
    }

    // MARK: - Model

    @Published var sttModel: String {
        didSet {
            guard !applyingImportedSettings, sttModel != oldValue else { return }
            if syncingFromEngine {
                config.sttModel = sttModel
                return
            }
            // Legacy bindings are requests too; leave the serving selection visible.
            let requested = sttModel
            syncingFromEngine = true
            sttModel = oldValue
            syncingFromEngine = false
            downloads.select(model: requested, kind: .stt)
        }
    }

    @Published var saveAudio: Bool {
        didSet {
            guard !applyingImportedSettings, saveAudio != oldValue else { return }
            config.saveAudio = saveAudio
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    /// Which languages the user dictates. Changing it re-selects the scope's
    /// recommended speech model — the setting answers “what should the
    /// default be”, so the model follows it (a user can pick any model in
    /// Models afterwards; the engine's status reply is the authoritative
    /// recommendation source, this mirrors it for the first-run case).
    @Published var languageScope: String = "multilingual" {
        didSet {
            guard !applyingImportedSettings, languageScope != oldValue else { return }
            config.languageScope = languageScope
            let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
            // The last status recommendation belongs to the OLD scope.
            // Compute for the new answer, never reuse that stale status.
            let recommended = STTModel.recommended(languageScope: languageScope, ramGB: ramGB)
            if sttModel != recommended {
                setSpeechModel(recommended)
            }
            supervisor?.send(["cmd": "reload_config"])
        }
    }

    /// The engine's scope-fitted STT recommendation from its latest status
    /// reply (nil before the first reply lands).
    @Published private(set) var recommendedSTTModel: String?

    /// What Velora does to background media while recording dictation (default: Muffle).
    @Published var soundWhileRecording: SoundWhileRecording = .muffle {
        didSet {
            guard !applyingImportedSettings, soundWhileRecording != oldValue else { return }
            config.soundWhileRecording = soundWhileRecording
            if soundWhileRecording != .muffle {
                muffleNeedsSystemAudioPermission = false
            }
        }
    }

    /// True after Muffle falls back to Lower because System Audio Recording access is off.
    @Published var muffleNeedsSystemAudioPermission: Bool = false

    // MARK: - Shortcuts

    @Published var hotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, hotkey != oldValue else { return }
            guard hotkey != editHotkey else {
                editHotkeyConflict = true
                hotkey = oldValue
                return
            }
            guard hotkey != proofreadHotkey else {
                proofreadHotkeyConflict = true
                hotkey = oldValue
                return
            }
            guard hotkey != actionHotkey else {
                actionHotkeyConflict = true
                hotkey = oldValue
                return
            }
            guard hotkey != streamTypingHotkey else {
                streamTypingHotkeyConflict = true
                hotkey = oldValue
                return
            }
            guard hotkey != dictateAndSendHotkey else {
                dictateAndSendHotkeyConflict = true
                hotkey = oldValue
                return
            }
            editHotkeyConflict = false
            proofreadHotkeyConflict = false
            actionHotkeyConflict = false
            streamTypingHotkeyConflict = false
            dictateAndSendHotkeyConflict = false
            config.hotkey = hotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var editHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, editHotkey != oldValue else { return }
            // The monitor deliberately ignores an edit hotkey equal to the
            // dictation hotkey (dictation wins) — accepting the recording
            // would silently disable Voice Edit, so reject it visibly. The same
            // applies to a collision with Action Mode, where the first role in
            // the table would silently win.
            guard editHotkey != hotkey, editHotkey != proofreadHotkey,
                  editHotkey != actionHotkey,
                  editHotkey != streamTypingHotkey,
                  editHotkey != dictateAndSendHotkey else {
                editHotkeyConflict = true
                editHotkey = oldValue
                return
            }
            editHotkeyConflict = false
            config.editHotkey = editHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var proofreadHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, proofreadHotkey != oldValue else { return }
            guard proofreadHotkey != hotkey, proofreadHotkey != editHotkey,
                  proofreadHotkey != streamTypingHotkey,
                  proofreadHotkey != actionHotkey,
                  proofreadHotkey != dictateAndSendHotkey else {
                proofreadHotkeyConflict = true
                proofreadHotkey = oldValue
                return
            }
            proofreadHotkeyConflict = false
            config.proofreadHotkey = proofreadHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var proofreadEnabled: Bool {
        didSet {
            guard !applyingImportedSettings, proofreadEnabled != oldValue else { return }
            config.proofreadEnabled = proofreadEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var streamTypingHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, streamTypingHotkey != oldValue else { return }
            guard streamTypingHotkey != hotkey,
                  streamTypingHotkey != editHotkey,
                  streamTypingHotkey != proofreadHotkey,
                  streamTypingHotkey != actionHotkey,
                  streamTypingHotkey != dictateAndSendHotkey else {
                streamTypingHotkeyConflict = true
                streamTypingHotkey = oldValue
                return
            }
            streamTypingHotkeyConflict = false
            config.streamTypingHotkey = streamTypingHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var streamTypingEnabled: Bool {
        didSet {
            guard !applyingImportedSettings, streamTypingEnabled != oldValue else { return }
            config.streamTypingEnabled = streamTypingEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var dictateAndSendHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, dictateAndSendHotkey != oldValue else { return }
            guard dictateAndSendHotkey != hotkey,
                  dictateAndSendHotkey != editHotkey,
                  dictateAndSendHotkey != proofreadHotkey,
                  dictateAndSendHotkey != streamTypingHotkey,
                  dictateAndSendHotkey != actionHotkey else {
                dictateAndSendHotkeyConflict = true
                dictateAndSendHotkey = oldValue
                return
            }
            dictateAndSendHotkeyConflict = false
            config.dictateAndSendHotkey = dictateAndSendHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var dictateAndSendEnabled: Bool {
        didSet {
            guard !applyingImportedSettings, dictateAndSendEnabled != oldValue else { return }
            config.dictateAndSendEnabled = dictateAndSendEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var sendWhileRecordingHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, sendWhileRecordingHotkey != oldValue else { return }
            guard sendWhileRecordingHotkey != hotkey,
                  sendWhileRecordingHotkey != dictateAndSendHotkey else {
                sendWhileRecordingHotkeyConflict = true
                sendWhileRecordingHotkey = oldValue
                return
            }
            sendWhileRecordingHotkeyConflict = false
            config.sendWhileRecordingHotkey = sendWhileRecordingHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var sendWhileRecordingEnabled: Bool {
        didSet {
            guard !applyingImportedSettings, sendWhileRecordingEnabled != oldValue else { return }
            config.sendWhileRecordingEnabled = sendWhileRecordingEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var sendWhileRecordingHotkeyConflict = false

    @Published var autoSendKey: AutoSendKey {
        didSet {
            guard !applyingImportedSettings, autoSendKey != oldValue else { return }
            config.autoSendKey = autoSendKey
        }
    }

    @Published var actionHotkey: Hotkey {
        didSet {
            guard !applyingImportedSettings, actionHotkey != oldValue else { return }
            guard actionHotkey != hotkey, actionHotkey != editHotkey,
                  actionHotkey != proofreadHotkey,
                  actionHotkey != streamTypingHotkey,
                  actionHotkey != dictateAndSendHotkey else {
                actionHotkeyConflict = true
                actionHotkey = oldValue
                return
            }
            actionHotkeyConflict = false
            config.actionHotkey = actionHotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var actionsEnabled: Bool {
        didSet {
            guard !applyingImportedSettings, actionsEnabled != oldValue else { return }
            config.actionsEnabled = actionsEnabled
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    @Published var backgroundActions: Bool {
        didSet {
            guard !applyingImportedSettings, backgroundActions != oldValue else { return }
            config.backgroundActions = backgroundActions
        }
    }

    @Published var actionShellAccess: Bool {
        didSet {
            guard !applyingImportedSettings, actionShellAccess != oldValue else { return }
            config.actionShellAccess = actionShellAccess
        }
    }

    @Published var actionBrainBackend: String {
        didSet {
            guard !applyingImportedSettings, actionBrainBackend != oldValue else { return }
            config.actionBrainBackend = actionBrainBackend
        }
    }

    /// Set when a recorder would make two shortcuts collide.
    @Published var editHotkeyConflict = false
    @Published var proofreadHotkeyConflict = false
    @Published var streamTypingHotkeyConflict = false
    @Published var dictateAndSendHotkeyConflict = false
    @Published var actionHotkeyConflict = false

    @Published var voiceEdit: Bool {
        didSet {
            guard !applyingImportedSettings, voiceEdit != oldValue else { return }
            config.voiceEdit = voiceEdit
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }
}
