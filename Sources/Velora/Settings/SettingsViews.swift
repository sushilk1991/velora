import SwiftUI

/// The ⌘, Settings window's rail, System Settings-style: five coloured-tile
/// rows, in this order. Everything that is content rather than preference
/// (History, Stats, Meetings, Dictionary, Modes) lives in the main window's
/// `MainPane`; About is its own small window.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, dictation, shortcuts, models, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L10n.text("General")
        case .dictation: return L10n.text("Dictation")
        case .shortcuts: return L10n.text("Shortcuts")
        case .models: return L10n.text("Models")
        case .advanced: return L10n.text("Advanced")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .dictation: return "mic.fill"
        case .shortcuts: return "keyboard.fill"
        case .models: return "cpu.fill"
        case .advanced: return "gearshape.2.fill"
        }
    }

    /// Sidebar icon tile color — deliberate, System Settings-style palette
    /// (one hue per section, not per row).
    var tileColor: Color {
        switch self {
        case .general: return .gray
        case .dictation: return .red
        case .shortcuts: return .blue
        case .models: return .purple
        case .advanced: return Color(nsColor: .darkGray)
        }
    }
}

/// Bundle identity shared by the sidebar header and the About pane — one
/// source for the marketing version, build number, and the real app icon.
enum VeloraAppInfo {
    static var shortVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.1.0"
    }

    static var buildNumber: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    /// The real bundled app icon — never an SF Symbol stand-in (a bare
    /// `swift build` binary falls back to the generic app icon).
    static var icon: NSImage {
        if let bundled = Bundle.main.image(forResource: "AppIcon") { return bundled }
        return NSApp.applicationIconImage ?? NSImage()
    }
}

// MARK: - Shared form pieces

/// Grouped-form section footer in the System Settings idiom: caption-sized,
/// secondary. Every footer goes through this so panes can't drift apart again
/// (they used to mix `.callout` and `.caption` and read as two designs).
/// Leading-aligned: a grouped Form trails its footers by default, which put
/// the header on the left and the footer on the right of every card.
struct SettingsFooter: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(L10n.text(text))
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Small capsule marking a feature that ships behind lowered expectations —
/// it works, it is tested, and it is still earning trust.
struct ExperimentalBadge: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    var body: some View {
        Text(L10n.text("EXPERIMENTAL"))
            .font(.system(size: 9, weight: .semibold))
            .kerning(0.5)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(VeloraStatus.warningText)
            .background(
                Capsule().fill(VeloraStatus.warning.opacity(0.15))
            )
            .accessibilityLabel(L10n.text("Experimental feature"))
    }
}

/// The bordered search field used by list-style panes (History, Dictionary) —
/// one look for in-pane search everywhere.
struct SettingsSearchBox: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let prompt: String
    @Binding var query: String
    var accessibilityLabel: String?

    var body: some View {
        HStack(spacing: VeloraSpacing.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(L10n.text(prompt), text: $query)
                .textFieldStyle(.plain)
                .accessibilityLabel(L10n.text(accessibilityLabel ?? prompt))
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("Clear search"))
            }
        }
        .padding(.horizontal, VeloraSpacing.s)
        .padding(.vertical, 6)
        // Card, not textBackgroundColor: the semantic color drops to #1E1E1E
        // in dark mode and reads as a hole in the canvas.
        .background(RoundedRectangle(cornerRadius: VeloraRadius.tile).fill(VeloraPanel.card))
        .overlay(RoundedRectangle(cornerRadius: VeloraRadius.tile).strokeBorder(Color(.separatorColor)))
    }
}


// MARK: - General

/// General: appearance, the pill, and every update setting — the settings a
/// first-day user reaches for. Everything operational moved to Advanced.
struct GeneralSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @State private var previewSounds = SoundPlayer()

    var body: some View {
        SettingsScrollCanvas {
            SettingsColumnPair {
                appearanceCard
                soundsCard
            } right: {
                updatesCard
                pillCard
            }
        }
    }

    private var appearanceCard: some View {
        GroupCard(header: L10n.text("Appearance")) {
            GroupRow(label: L10n.text("Theme")) {
                Picker(L10n.text("Appearance"), selection: $model.appearance) {
                    Text(L10n.text("System")).tag("system")
                    Text(L10n.text("Light")).tag("light")
                    Text(L10n.text("Dark")).tag("dark")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Interface language"),
                sub: L10n.text("Changes menus and settings. Dictation language is set separately.")
            ) {
                CapsuleOptionMenu(
                    L10n.text("Interface language"),
                    value: model.interfaceLanguage.title,
                    selection: $model.interfaceLanguage,
                    items: InterfaceLanguage.allCases.map { CapsuleMenuItem($0, title: $0.title) }
                )
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Launch Velora at login",
                subtitle: "Start quietly in the menu bar when you sign in.",
                isOn: $model.launchAtLogin)
        }
    }

    private var pillCard: some View {
        GroupCard(
            header: L10n.text("Dictation pill"),
            footer: "You can also hide it from its right-click menu."
        ) {
            GroupRow(label: L10n.text("Show pill")) {
                CapsuleOptionMenu(
                    L10n.text("Show pill"),
                    value: L10n.text(pillVisibility.wrappedValue.title),
                    selection: pillVisibility,
                    items: PillVisibility.allCases.map { CapsuleMenuItem($0, title: L10n.text($0.title)) }
                )
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Recording view"),
                sub: L10n.text("Live Card shows your current line while speaking. Dictate & Send always uses the Live Card.")
            ) {
                Picker(L10n.text("Recording view"), selection: $model.showLiveWords) {
                    Text(L10n.text("Compact Pill")).tag(false)
                    Text(L10n.text("Live Card")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            GroupDivider()
            SettingsDisclosureRow(title: "Preview the pill") {
                HUDPreviewView(model: model)
            }
        }
    }

    private var soundsCard: some View {
        GroupCard(header: L10n.text("Sound and feedback")) {
            SettingsToggleRow(
                title: "Play sounds",
                subtitle: "Subtle cues for recording start, release, completion, and errors.",
                isOn: $model.soundsEnabled)
            if model.soundsEnabled {
                GroupDivider()
                GroupRow(label: L10n.text("Sound set")) {
                    CapsuleOptionMenu(
                        L10n.text("Sound set"),
                        value: model.soundSet.title,
                        selection: $model.soundSet,
                        items: SoundSet.allCases.map { CapsuleMenuItem($0, title: $0.title) }
                    )
                }
                GroupDivider()
                GroupRow(label: L10n.text("Sound volume")) {
                    HStack(spacing: VeloraSpacing.s) {
                        Slider(value: $model.soundVolume, in: 0...100)
                            .frame(width: 140)
                            .accessibilityLabel(L10n.text("Sound volume"))
                        Text("\(Int(model.soundVolume.rounded()))%")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
                GroupDivider()
                VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                    Text(L10n.text("Preview cues"))
                        .font(.system(size: 13))
                    HStack(spacing: VeloraSpacing.xs) {
                        Button(L10n.text("Start")) { previewSounds.play(.start, preview: true) }
                        Button(L10n.text("Release")) { previewSounds.play(.preStop, preview: true) }
                        Button(L10n.text("Stop")) { previewSounds.play(.stop, preview: true) }
                        Button(L10n.text("No speech")) { previewSounds.play(.noResult, preview: true) }
                        Button(L10n.text("Error")) { previewSounds.play(.error, preview: true) }
                    }
                    .buttonStyle(.capsule)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, VeloraSpacing.m)
            }
        }
    }

    private var updatesCard: some View {
        GroupCard(
            header: L10n.text("Updates"),
            footer: "Checks GitHub once a day and sends nothing about you or what you dictate. Before installing an update, Velora checks Apple's signature and notarization."
        ) {
            GroupRow(
                label: L10n.format("Version %@", VeloraAppInfo.shortVersion),
                sub: model.updateCheckStatus
            ) {
                UpdateActionRow(model: model, checkStatusPlacement: .caller)
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Check for updates automatically",
                isOn: $model.updateChecks)
            GroupDivider()
            SettingsToggleRow(
                title: "Download and install updates automatically",
                isOn: $model.autoInstallUpdates,
                disabled: !model.updateChecks)
            GroupDivider()
            GroupRow(label: L10n.text("Release notes")) {
                Button(L10n.text("View Release History…")) { model.openReleaseHistory() }
                    .buttonStyle(.capsule)
            }
        }
    }

    /// The one pill picker over `hud.visible` + `hud.alwaysVisible`.
    private var pillVisibility: Binding<PillVisibility> {
        Binding(
            get: {
                PillVisibility(visible: model.hudVisible, alwaysVisible: model.hudAlwaysVisible)
            },
            set: { choice in
                model.hudAlwaysVisible = choice.alwaysVisible(keeping: model.hudAlwaysVisible)
                model.hudVisible = choice.visible
            })
    }
}

/// Update controls mirroring the updater's state with the shared
/// `UpdateCopy` vocabulary: check → download progress → verify → restart.
/// Failures show the reason and keep both Try Again and Check Now within
/// reach. Shared by Settings › General › Updates and the About window.
struct UpdateActionRow: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    /// Where the last check's result ("This is the latest version.") shows.
    enum CheckStatusPlacement {
        /// Beside the buttons (About).
        case inline
        /// The caller shows it, under Settings' "Version X" label.
        case caller
    }

    @ObservedObject var model: SettingsModel
    /// The idle-state button title ("Check Now" in the Updates section,
    /// "Check for Updates" in About).
    var checkLabel = "Check Now"
    var checkStatusPlacement: CheckStatusPlacement = .inline

    private static let progressWidth: CGFloat = 160

    var body: some View {
        HStack(spacing: VeloraSpacing.m) {
            switch model.updateState {
            case .downloading(_, let progress):
                ProgressView(value: progress)
                    .frame(maxWidth: Self.progressWidth)
                caption(stateCaption)
                Button(L10n.text("Cancel")) { model.cancelUpdateDownload() }
            case .verifying, .installing:
                ProgressView().controlSize(.small)
                caption(stateCaption)
            case .ready:
                Button(model.updateInstallsWhenReady
                       ? UpdateCopy.waitingTitle : UpdateCopy.restartTitle) {
                    model.installStagedUpdate()
                }
                .disabled(model.updateInstallsWhenReady)
                if model.availableUpdate != nil {
                    Button(L10n.text("Release Notes…")) { model.showUpdateWindow() }
                }
                caption(stateCaption)
            case .failed:
                if model.canInstallUpdateInPlace {
                    Button(UpdateCopy.tryAgainTitle) { model.showUpdateWindow() }
                } else {
                    Button(UpdateCopy.releasesPageTitle) { model.openReleasesPage() }
                }
                Button(checkLabel) { model.checkForUpdatesNow() }
                caption(stateCaption)
                caption(checkStatus)
            case .idle:
                // One button: the update once one is known, else Check Now.
                if let update = model.availableUpdate {
                    if model.canInstallUpdateInPlace {
                        Button(UpdateCopy.updateTitle(update.version)) {
                            model.showUpdateWindow()
                        }
                    } else {
                        Button(UpdateCopy.releasesPageTitle) { model.openReleasesPage() }
                    }
                } else {
                    Button(checkLabel) { model.checkForUpdatesNow() }
                }
                caption(checkStatus)
            }
        }
    }

    private var checkStatus: String? {
        checkStatusPlacement == .inline ? model.updateCheckStatus : nil
    }

    private var stateCaption: String? {
        UpdateCopy.caption(
            for: model.updateState, installsWhenReady: model.updateInstallsWhenReady,
            waitingFor: model.updateWaitingFor)
    }

    @ViewBuilder
    private func caption(_ text: String?) -> some View {
        if let text {
            Text(L10n.text(text))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Dictation

/// Dictation: input (mic, language, how the shortcut behaves), writing
/// behaviour, and recordings. Terminal cleanup moved to Advanced › Terminals.
struct DictationSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @State private var archiveSize: String = "…"
    @State private var inputDevices: [AudioInputDevices.Device] = []
    @State private var screenRecordingGranted = Permissions.screenRecordingGranted
    @State private var requestedScreenRecording = false

    /// ISO language hints shared by Qwen3-ASR and Whisper.
    private static let languages: [(String, String)] = [
        ("auto", "Auto-detect"), ("en", "English"), ("hi", "Hindi"),
        ("es", "Spanish"), ("zh", "Mandarin Chinese"), ("ar", "Arabic"),
        ("fr", "French"), ("pt", "Portuguese"), ("de", "German"),
        ("it", "Italian"), ("ja", "Japanese"),
    ]

    var body: some View {
        SettingsScrollCanvas {
            SettingsColumnPair {
                inputCard
                KeyboardRoutingSettingsView(model: model)
                deliveryCard
            } right: {
                writingCard
                screenContextCard
                recordingsCard
            }
        }
        .task(id: model.saveAudio) { archiveSize = await Self.archiveSizeDescription() }
        .onAppear {
            AudioInputDevices.beginObserving()
            inputDevices = AudioInputDevices.displayList()
            screenRecordingGranted = Permissions.screenRecordingGranted
        }
        .onReceive(NotificationCenter.default.publisher(for: .veloraAudioInputDevicesChanged)) { _ in
            inputDevices = AudioInputDevices.displayList()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            screenRecordingGranted = Permissions.screenRecordingGranted
            if screenRecordingGranted {
                requestedScreenRecording = false
            }
        }
    }

    private var selectedMicrophoneName: String {
        guard let uid = model.inputDeviceUID else { return L10n.text("System Default") }
        return inputDevices.first(where: { $0.uid == uid })?.name
            ?? L10n.text("Chosen Microphone (Not Connected)")
    }

    private var microphoneMenuItems: [CapsuleMenuItem<String?>] {
        var items: [CapsuleMenuItem<String?>] = [
            CapsuleMenuItem(nil, title: L10n.text("System Default")),
        ]
        items.append(contentsOf: inputDevices.map {
            CapsuleMenuItem(Optional($0.uid), title: $0.name)
        })
        if let uid = model.inputDeviceUID,
           !inputDevices.contains(where: { $0.uid == uid }) {
            items.append(CapsuleMenuItem(Optional(uid), title: L10n.text("Chosen Microphone (Not Connected)"), separatorBefore: true))
        }
        return items
    }

    private var selectedLanguageName: String {
        let match = Self.languages.first(where: { $0.0 == model.language })?.1 ?? model.language
        return L10n.text(match)
    }

    private var inputCard: some View {
        GroupCard(
            header: L10n.text("Microphone and audio"),
            footer: "Velora keeps using a chosen microphone when AirPods or another input connect."
        ) {
            GroupRow(label: L10n.text("Microphone")) {
                CapsuleOptionMenu(
                    L10n.text("Microphone"),
                    value: selectedMicrophoneName,
                    selection: $model.inputDeviceUID,
                    items: microphoneMenuItems
                )
            }
            GroupDivider()
            GroupRow(label: L10n.text("Language")) {
                CapsuleOptionMenu(
                    L10n.text("Language"),
                    value: selectedLanguageName,
                    selection: $model.language,
                    items: Self.languages.map { CapsuleMenuItem($0.0, title: L10n.text($0.1)) }
                )
            }
            GroupDivider()
            soundWhileRecordingRow
        }
    }

    private var effectiveSoundWhileRecording: SoundWhileRecording {
        if model.soundWhileRecording == .muffle && !SoundWhileRecording.supportsMuffle {
            return .lower
        }
        return model.soundWhileRecording
    }

    private var soundWhileRecordingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                Text(L10n.text("Sound while recording"))
                    .font(.system(size: 13))
                Spacer(minLength: VeloraSpacing.s)
                CapsuleOptionMenu(
                    L10n.text("Sound while recording"),
                    value: L10n.text(effectiveSoundWhileRecording.title),
                    selection: $model.soundWhileRecording,
                    items: SoundWhileRecording.availableCases.map {
                        CapsuleMenuItem($0, title: L10n.text($0.title))
                    }
                )
            }
            Text(L10n.text(effectiveSoundWhileRecording.subtitle))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if effectiveSoundWhileRecording == .muffle && model.muffleNeedsSystemAudioPermission {
                HStack(spacing: VeloraSpacing.s) {
                    Text(L10n.text("System Audio Recording is off — using Lower until allowed."))
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: VeloraSpacing.xs)
                    Button(L10n.text("Open System Settings")) {
                        Permissions.openScreenRecordingSettings()
                    }
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.s)
    }

    private var deliveryCard: some View {
        GroupCard(header: L10n.text("Delivery")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: VeloraSpacing.m) {
                    Text(L10n.text("Result"))
                        .font(.system(size: 13))
                    Spacer(minLength: VeloraSpacing.s)
                    CapsuleOptionMenu(
                        L10n.text("Result"),
                        value: L10n.text(model.dictationDelivery.title),
                        selection: $model.dictationDelivery,
                        items: DictationDelivery.allCases.map { CapsuleMenuItem($0, title: L10n.text($0.title)) }
                    )
                }
                Text(L10n.text("If insertion is blocked, your words stay on the clipboard. A copy you make during delivery always wins."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.s)
            GroupDivider()
            SettingsToggleRow(
                title: "Show provisional words while speaking",
                subtitle: "Displays live speech feedback inside the dictation pill.",
                isOn: $model.showLiveWords)
        }
    }

    private var writingCard: some View {
        GroupCard(header: L10n.text("Writing and cleanup")) {
            SettingsToggleRow(
                title: "Speech only",
                subtitle: "Turns Smart Writing off: no AI rewriting or writing-model download. Voice Edit and Action Mode need Smart Writing.",
                isOn: Binding(
                    get: { !model.cleanupEnabled },
                    set: { model.cleanupEnabled = !$0 }))
            GroupDivider()
            SettingsToggleRow(
                title: "Remove hesitation sounds without AI rewriting",
                subtitle: "Removes standalone um and uh in Speech only. As Heard and technical modes keep their words.",
                isOn: $model.removeHesitations)
            GroupDivider()
            SettingsToggleRow(
                title: "Automatic punctuation",
                isOn: $model.autoPunctuation,
                disabled: !model.cleanupEnabled)
            GroupDivider()
            SettingsToggleRow(
                title: "Voice commands",
                subtitle: "\u{201C}Scratch that\u{201D} undoes, \u{201C}new line\u{201D} presses Return.",
                isOn: $model.voiceCommands)
            GroupDivider()
            SettingsToggleRow(
                title: "Write other languages in English letters",
                subtitle: "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947} becomes \u{201C}namaste\u{201D}. The words stay yours.",
                isOn: $model.romanizeOutput)
        }
    }

    private var screenContextCard: some View {
        GroupCard(
            header: L10n.text("Screen context"),
            footer: "While you dictate, Velora reads text near the cursor to spell names and terms right, and has no switch to turn this off. Nothing it reads is saved, password fields are skipped, and Screen Recording only adds on-device reading of text in images."
        ) {
            GroupRow(
                label: L10n.text("On-device screen text recognition"),
                sub: L10n.text(screenRecordingGranted
                    ? "Screen Recording access is enabled for reading text in images."
                    : "Helps spell names and technical terms visible on screen.")
            ) {
                if screenRecordingGranted {
                    Label(L10n.text("Allowed"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeloraStatus.success)
                } else {
                    Button(L10n.text("Allow Access…")) {
                        requestedScreenRecording = true
                        Permissions.requestScreenText()
                    }
                    .buttonStyle(.capsule)
                }
            }
            if !screenRecordingGranted && requestedScreenRecording {
                GroupDivider()
                HStack(spacing: VeloraSpacing.s) {
                    Text(L10n.text("Already enabled in System Settings? Quit and reopen Velora so macOS applies Screen Recording access."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: VeloraSpacing.s)
                    Button(L10n.text("Recheck")) {
                        screenRecordingGranted = Permissions.screenRecordingGranted
                    }
                    .buttonStyle(.capsule)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, VeloraSpacing.s)
            }
        }
    }

    private var recordingsCard: some View {
        GroupCard(
            header: L10n.text("Audio archive"),
            headerCaption: archiveSize == "…" ? nil : archiveSize,
            footer: recordingsFooter
        ) {
            SettingsToggleRow(
                title: "Keep audio recordings",
                subtitle: "Saves compressed Ogg Opus clips locally so you can replay or reprocess past dictations.",
                isOn: $model.saveAudio)
        }
    }

    /// "1.2 GB on disk, kept for 180 days. Your voice never leaves this Mac."
    private var recordingsFooter: String {
        let days = Int(model.audioRetentionDays)
        let retention = "kept for \(days) days"
        if archiveSize == "…" {
            return "Kept for \(days) days. Your voice never leaves this Mac."
        }
        return "\(archiveSize) on disk, \(retention). Your voice never leaves this Mac."
    }

    /// Sums the archived-clip directory size off the main thread.
    private static func archiveSizeDescription() async -> String {
        let path = AppConfig.audioDirectory.path
        return await Task.detached(priority: .utility) { () -> String in
            let fm = FileManager.default
            guard fm.fileExists(atPath: path),
                  let files = fm.enumerator(atPath: path)
            else { return "Nothing" }
            var total: Int64 = 0
            while let file = files.nextObject() as? String {
                let attrs = try? fm.attributesOfItem(atPath: path + "/" + file)
                total += (attrs?[.size] as? Int64) ?? 0
            }
            return total == 0 ? "Nothing"
                : ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        }.value
    }
}

// MARK: - Models

/// Models: direct, scannable model picker for Speech and Writing models
/// (inspired by Hex's zero-nesting clarity), with inline downloaded state,
/// live download progress, and one-click removal of unused local weights.
struct ModelSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storageUsed: String = Self.calculating
    @State private var cachedModels: [ModelStorage.CachedModel] = []
    @State private var removalCandidate: String?
    @State private var restartCandidate: ModelDownload?
    @State private var speechFilter: SpeechFilter = .all
    /// Snapshot fixtures only: stands in for the disk scan so offscreen
    /// renders can show the "Downloaded" state. Production leaves it nil.
    var previewCachedModels: [ModelStorage.CachedModel]?

    private enum SpeechFilter: String, CaseIterable, Identifiable {
        case all, downloaded
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All"
            case .downloaded: return "On Mac"
            }
        }
    }

    /// Shown in the storage header until the first disk scan finishes.
    private static let calculating = "Calculating…"

    private struct Choice: Identifiable {
        let id: String
        let name: String
        let detail: String
        let size: String
        let isRecommended: Bool
    }

    /// The disk scan, or the snapshot fixture standing in for it.
    private var knownCachedModels: [ModelStorage.CachedModel] { previewCachedModels ?? cachedModels }

    private var storageCaption: String {
        guard let previewCachedModels else { return storageUsed }
        return Self.sizeLabel(previewCachedModels, empty: "No models downloaded")
    }

    private var cachedByID: [String: ModelStorage.CachedModel] {
        Dictionary(uniqueKeysWithValues: knownCachedModels.map { ($0.id, $0) })
    }

    private var speechChoices: [Choice] {
        let engine = model.sttEngineModels
        let recommended = model.speechRecommendation
        let base: [Choice]
        if !engine.isEmpty {
            base = engine.map {
                Choice(
                    id: $0.id, name: $0.displayName,
                    detail: $0.description, size: $0.size,
                    isRecommended: $0.id == recommended)
            }
        } else {
            base = STTModel.all.map {
                Choice(
                    id: $0.id, name: $0.displayName,
                    detail: $0.languages, size: $0.size,
                    isRecommended: $0.id == recommended)
            }
        }
        return sortChoices(base, selected: model.sttModel)
    }

    private var visibleSpeechChoices: [Choice] {
        guard speechFilter == .downloaded else { return speechChoices }
        let cached = cachedByID
        return speechChoices.filter { choice in
            choice.id == model.sttModel || cached[choice.id] != nil
        }
    }

    /// The three Smart Writing answers in onboarding's order, LFM3 Fast
    /// first. Max Accuracy names the 4B precision this Mac's memory gets.
    /// Copy comes from the app catalog so it matches onboarding; sizes come
    /// from the engine registry once it has reported.
    private var smartWritingRows: [(answer: SmartWritingChoice, choice: Choice)] {
        let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return SmartWritingChoice.allCases.map { answer in
            guard let id = answer.cleanupModelID(ramGB: ramGB) else {
                return (answer, Choice(
                    id: Self.smartWritingOffID, name: L10n.text("Off (Speech Only)"),
                    detail: L10n.text("Types exactly what you said, instantly. Voice Edit and Action Mode need Smart Writing."),
                    size: "", isRecommended: false))
            }
            let catalog = CleanupModel.catalog(id)
            let advertised = model.cleanupEngineModels.first { $0.id == id }
            return (answer, Choice(
                id: id,
                name: L10n.text(catalog?.displayName ?? advertised?.displayName ?? id),
                detail: L10n.text(catalog?.detail ?? advertised?.description ?? ""),
                size: advertised?.size ?? catalog?.size ?? "",
                isRecommended: answer == .fast))
        }
    }

    private static let smartWritingOffID = "smart-writing-off"

    /// Writing models the engine offers beyond the three answers (the other
    /// 4B precision, older tiers), so a choice made before stays visible.
    private var otherCleanupChoices: [Choice] {
        let curated = Set(smartWritingRows.map(\.choice.id))
        let others = model.cleanupEngineModels.filter { !curated.contains($0.id) }.map {
            Choice(
                id: $0.id, name: $0.displayName,
                detail: $0.description, size: $0.size,
                isRecommended: false)
        }
        return sortChoices(others, selected: model.cleanupModel)
    }

    private func sortChoices(_ choices: [Choice], selected: String) -> [Choice] {
        choices.sorted { lhs, rhs in
            if (lhs.id == selected) != (rhs.id == selected) {
                return lhs.id == selected
            }
            if lhs.isRecommended != rhs.isRecommended {
                return lhs.isRecommended
            }
            let leftBytes = ModelChoiceOrder.downloadBytes(lhs.size)
            let rightBytes = ModelChoiceOrder.downloadBytes(rhs.size)
            if leftBytes != rightBytes { return leftBytes < rightBytes }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func chooseWhisperModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose whisper.cpp .bin or .gguf weights. Velora uses the original file in place. It never copies, changes, or deletes it. OpenAI .pt and MLX weights use different formats."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.setSpeechModel(url.path)
        }
    }

    /// Selected choices and in-flight models remain protected from deletion.
    private var activeModelIDs: Set<String> {
        Set([model.sttModel, model.cleanupModel].filter { !$0.isEmpty })
            .union(model.downloads.protectedModels)
    }

    /// Failures the rows cannot resolve on their own. Progress lives inline
    /// in each row, so the banner appears only when something needs a hand.
    private var downloadAlerts: [ModelDownload] {
        model.downloads.downloads.filter { item in
            model.downloads.isUserVisibleFailure(item)
                && model.downloads.abandoned[item.kind] != item.model
        }
    }

    private var hasDownloadAlert: Bool {
        !downloadAlerts.isEmpty
            || !model.downloads.selectionErrors.isEmpty
            || model.storageError != nil
    }

    /// The writing model serving now, counting the LFM3 default before the
    /// engine names one.
    private var activeWritingID: String {
        let id = model.activeWritingModelID
        if id.isEmpty, model.cleanupEnabled, model.smartWritingChoice == .fast {
            return CleanupModel.recommendedFastID
        }
        return id
    }

    private func rowPhase(_ id: String, kind: DownloadKind) -> ModelRowPhase {
        let active = kind == .stt ? model.sttModel : activeWritingID
        let phase = model.downloads.rowPhase(
            model: id, kind: kind, active: active, cached: cachedByID[id] != nil)
        // Turning Smart Writing back on reloads the saved model: it is the
        // pick in flight even though it already names the serving one.
        if kind == .cleanup, phase == .active, model.downloads.pending[.cleanup] == id,
           !model.cleanupLoaded {
            return .loading
        }
        return phase
    }

    private var customSpeechPathActive: Bool {
        !model.sttModel.isEmpty && !speechChoices.contains(where: { $0.id == model.sttModel })
    }

    var body: some View {
        SettingsScrollCanvas {
            if hasDownloadAlert {
                downloadBannerCard
            }
            SettingsColumnPair {
                speechModelsCard
            } right: {
                writingModelsCard
                customAndStorageCard
            }
        }
        .task(id: model.storageRevision) { await refreshStorage() }
        .onAppear { model.requestStatus() }
        .alert("Remove Velora model copies?", isPresented: Binding(
            get: { removalCandidate != nil },
            set: { if !$0 { removalCandidate = nil } })) {
                Button(L10n.text("Cancel"), role: .cancel) { removalCandidate = nil }
                Button(L10n.text("Remove"), role: .destructive) {
                    if let id = removalCandidate { model.removeModelCopies(id) }
                    removalCandidate = nil
                }
            } message: {
                Text(L10n.text("Only inactive copies managed by Velora are removed. Shared Hub files and imported models stay on your Mac. You can download the model again later."))
            }
            .alert(L10n.text("Restart Download?"), isPresented: Binding(
                get: { restartCandidate != nil },
                set: { if !$0 { restartCandidate = nil } })) {
                    Button(L10n.text("Restart Download"), role: .destructive) {
                        if let item = restartCandidate { model.downloads.request(item, .restart) }
                        restartCandidate = nil
                    }
                    Button(L10n.text("Cancel"), role: .cancel) { restartCandidate = nil }
                } message: {
                    Text(L10n.text("Discard this attempt’s incomplete files. Completed files and installed models stay."))
                }
    }

    private var speechModelsCard: some View {
        GroupCard(
            header: L10n.text("Speech models"),
            headerCaption: storageCaption == Self.calculating ? nil : storageCaption,
            footer: "Models download once and run locally on this Mac. Switching languages picks the best default for that scope."
        ) {
            GroupRow(label: L10n.text("Languages")) {
                Picker(L10n.text("Languages you dictate"), selection: $model.languageScope) {
                    Text(L10n.text("Auto · Multilingual")).tag("multilingual")
                    Text(L10n.text("English Only")).tag("english")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            if !knownCachedModels.isEmpty {
                GroupDivider()
                HStack {
                    Text(L10n.text("Choose a model"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker(L10n.text("Filter models"), selection: $speechFilter) {
                        ForEach(SpeechFilter.allCases) { filter in
                            Text(L10n.text(filter.title)).tag(filter)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, VeloraSpacing.s)
            }
            if customSpeechPathActive {
                GroupDivider()
                GroupRow(
                    label: shortName(model.sttModel),
                    sub: L10n.text("Custom local Whisper weights in use.")
                ) {
                    activeBadge(untilReady: model.downloads.pending[.stt] != nil)
                }
            }
            let choices = visibleSpeechChoices
            if choices.isEmpty {
                GroupDivider()
                Text(L10n.text("No downloaded speech models yet. Switch to All to pick one."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, VeloraSpacing.m)
            } else {
                ForEach(choices) { choice in
                    GroupDivider()
                    modelCatalogRow(
                        choice: choice,
                        kind: .stt,
                        phase: rowPhase(choice.id, kind: .stt),
                        disabled: !model.downloads.isCurrent && !model.sttEngineModels.isEmpty
                    ) {
                        model.setSpeechModel(choice.id)
                    }
                }
            }
        }
    }

    private var customAndStorageCard: some View {
        GroupCard(
            header: L10n.text("Files and cache"),
            headerCaption: storageCaption
        ) {
            GroupRow(
                label: L10n.text("Custom Whisper weights"),
                sub: L10n.text("Use a local .bin or .gguf file in place without copying.")
            ) {
                Button(L10n.text("Choose File…")) { chooseWhisperModel() }
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Model cache folder"),
                sub: L10n.text("Downloaded weights and prepared caches on this Mac.")
            ) {
                Button(L10n.text("Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([ModelStorage.hubURL])
                }
                .buttonStyle(.capsule)
            }
        }
    }

    private var writingModelsCard: some View {
        let writingDisabled = model.legacyNativeCleanup.switching || !model.downloads.isCurrent
        let others = otherCleanupChoices
        return GroupCard(
            header: L10n.text("Smart Writing"),
            headerCaption: L10n.text(!model.cleanupEnabled ? "Off" : model.cleanupLoaded ? "Loaded" : "Standby"),
            footer: "LFM3 Fast handles most dictation in about 60 ms. Qwen 4B is about 3× slower and stronger on dense edits and long meetings. Save memory unloads the writing model while idle; speech models stay ready."
        ) {
            ForEach(Array(smartWritingRows.enumerated()), id: \.element.choice.id) { index, row in
                if index > 0 { GroupDivider() }
                modelCatalogRow(
                    choice: row.choice,
                    kind: .cleanup,
                    // Fast also covers the default before the engine names a
                    // model, and LFM3 run through the old trial switch.
                    phase: row.answer == .off
                        ? (!model.cleanupEnabled && model.downloads.pending[.cleanup] == nil
                           ? .active : .idle)
                        : rowPhase(row.choice.id, kind: .cleanup),
                    disabled: row.answer != .off && writingDisabled
                ) {
                    model.selectSmartWriting(row.answer)
                }
            }
            if !others.isEmpty {
                GroupDivider()
                Text(L10n.text("Other writing models"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, VeloraSpacing.s)
                    .accessibilityAddTraits(.isHeader)
                ForEach(others) { choice in
                    modelCatalogRow(
                        choice: choice,
                        kind: .cleanup,
                        phase: rowPhase(choice.id, kind: .cleanup),
                        disabled: writingDisabled
                    ) {
                        model.selectWritingModel(choice.id)
                    }
                }
            }
            if let error = model.legacyNativeCleanup.error {
                GroupDivider()
                Text(error)
                    .font(.caption).foregroundStyle(VeloraStatus.warningText)
                    .padding(.horizontal, 14).padding(.vertical, VeloraSpacing.s)
            }
            GroupDivider()
            GroupRow(label: L10n.text("Idle memory policy")) {
                CapsuleOptionMenu(
                    L10n.text("Writing model readiness"),
                    value: model.cleanupMemoryPolicy.title,
                    selection: $model.cleanupMemoryPolicy,
                    items: CleanupMemoryPolicy.allCases.map { CapsuleMenuItem($0, title: $0.title) }
                )
            }
            if model.cleanupMemoryPolicy == .saveMemory {
                GroupDivider()
                GroupRow(label: L10n.text("Release after idle")) {
                    Stepper("\(Int(model.cleanupIdleMinutes)) min",
                            value: $model.cleanupIdleMinutes, in: 1...120, step: 1)
                        .monospacedDigit()
                }
            }
        }
    }

    /// Only what needs a decision: a failed or stalled download, a refused
    /// switch, a storage error. In-progress work is told inside its row.
    private var downloadBannerCard: some View {
        GroupCard(header: L10n.text("Needs attention")) {
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                ForEach(downloadAlerts) { item in
                    downloadAlertRow(item)
                }
                ForEach([DownloadKind.stt, .cleanup], id: \.rawValue) { kind in
                    if let error = model.downloads.selectionErrors[kind],
                       !downloadAlerts.contains(where: { $0.kind == kind }) {
                        alertLine(error)
                    }
                }
                if let error = model.storageError {
                    alertLine(error)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.m)
        }
    }

    private func alertLine(_ text: String) -> some View {
        Label {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(VeloraStatus.warning)
        }
    }

    private func downloadAlertRow(_ item: ModelDownload) -> some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                alertLine(L10n.format(
                    item.state == .retry_wait ? "%@ paused, retrying shortly" : "%@ couldn’t finish",
                    displayName(item.model, kind: item.kind)))
                if let message = item.error?.message {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 22)
                }
            }
            Spacer(minLength: VeloraSpacing.s)
            if item.retryAllowed {
                Button(L10n.text("Retry")) { model.downloads.request(item, .retry) }
                    .buttonStyle(.capsule)
                    .disabled(!model.downloads.canAct(item, .retry))
            }
            if item.restartAllowed {
                Button(L10n.text("Restart…")) { restartCandidate = item }
                    .buttonStyle(.capsule)
                    .disabled(!model.downloads.canAct(item, .restart))
            }
        }
    }

    private func displayName(_ id: String, kind: DownloadKind) -> String {
        if kind == .stt {
            if let engine = model.sttEngineModels.first(where: { $0.id == id }) { return engine.displayName }
            if let catalog = STTModel.all.first(where: { $0.id == id }) { return catalog.displayName }
        } else {
            if let catalog = CleanupModel.catalog(id) { return catalog.displayName }
            if let engine = model.cleanupEngineModels.first(where: { $0.id == id }) { return engine.displayName }
        }
        return shortName(id)
    }

    // MARK: Model catalog row

    private func modelCatalogRow(
        choice: Choice,
        kind: DownloadKind,
        phase: ModelRowPhase,
        disabled: Bool,
        onSelect: @escaping () -> Void
    ) -> some View {
        let cached = cachedByID[choice.id]
        let canRemove = cached.map { ModelStorage.canRemove($0, protected: activeModelIDs) } ?? false
        let isChosen = phase.isChosen

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: VeloraSpacing.s) {
                Button(action: onSelect) {
                    HStack(alignment: .top, spacing: VeloraSpacing.m) {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isChosen
                                             ? AnyShapeStyle(VeloraBrand.accent)
                                             : AnyShapeStyle(.tertiary))
                            .padding(.top, 1)
                            .contentTransition(.symbolEffect(.replace))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(choice.name)
                                    .font(.system(size: 13, weight: isChosen ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if choice.isRecommended {
                                    modelBadge("Recommended", tint: VeloraBrand.accent)
                                }
                                if phase == .downloaded {
                                    modelBadge("Downloaded", tint: .secondary)
                                        .help(L10n.text("Already on this Mac. Switching is instant."))
                                }
                            }
                            if !choice.detail.isEmpty {
                                Text(choice.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: VeloraSpacing.s)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityAddTraits(isChosen ? .isSelected : [])

                VStack(alignment: .trailing, spacing: 3) {
                    if !choice.size.isEmpty {
                        Text(choice.size)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if phase == .active {
                        activeBadge(untilReady: false)
                    } else if phase == .activeUntilReady {
                        activeBadge(untilReady: true)
                    }
                }

                if canRemove {
                    Button {
                        removalCandidate = choice.id
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.downloads.isCurrent)
                    .help(L10n.text("Remove downloaded copy"))
                    .accessibilityLabel(L10n.format("Remove %@", choice.name))
                }
            }
            if phase.isInFlight || isFailure(phase) {
                rowStatus(phase, kind: kind)
                    .padding(.leading, 26)  // under the name, past the 14 pt mark + 12 pt gap
                    .padding(.top, VeloraSpacing.s)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isChosen ? VeloraBrand.accent.opacity(0.06) : Color.clear)
        .animation(reduceMotion ? nil : VeloraMotion.quick, value: phase)
    }

    private func isFailure(_ phase: ModelRowPhase) -> Bool {
        if case .failed = phase { return true }
        return false
    }

    /// "Active" in accent; "Active until ready" quieter, on the row that
    /// keeps serving dictation while the new pick gets ready.
    private func activeBadge(untilReady: Bool) -> some View {
        Text(L10n.text(untilReady ? "Active until ready" : "Active"))
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(untilReady ? AnyShapeStyle(.secondary) : AnyShapeStyle(VeloraBrand.accent))
            .lineLimit(1)
            .fixedSize()
            .help(untilReady
                  ? L10n.text("Dictation keeps using this model until the new one is ready.")
                  : "")
    }

    private func modelBadge(_ text: String, tint: Color) -> some View {
        Text(L10n.text(text))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tint.opacity(0.14)))
            .fixedSize()
    }

    /// The selected row's own story: what is happening, how far along, how
    /// long is left, and a way out.
    @ViewBuilder
    private func rowStatus(_ phase: ModelRowPhase, kind: DownloadKind) -> some View {
        let canCancel = model.canCancelPendingSelection(kind)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                switch phase {
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(VeloraStatus.warning)
                case .downloading:
                    EmptyView()
                default:
                    ProgressView().controlSize(.mini)
                }
                Text(Self.statusText(phase))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(isFailure(phase)
                                     ? AnyShapeStyle(VeloraStatus.warningText)
                                     : AnyShapeStyle(VeloraBrand.accent))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: VeloraSpacing.s)
                if canCancel && phase.isInFlight {
                    Button(L10n.text("Cancel")) { model.cancelPendingSelection(kind) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeloraBrand.link)
                        .help(L10n.text("Stop switching and keep the current model."))
                }
            }
            if case .downloading(let progress) = phase {
                HStack(spacing: VeloraSpacing.s) {
                    ThinProgressBar(fraction: progress.fraction)
                    Text(progress.bytes)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func statusText(_ phase: ModelRowPhase) -> String {
        let selected = L10n.text("Selected")
        switch phase {
        case .preparing:
            return "\(selected) · \(L10n.text("Preparing download…"))"
        case .downloading(let progress):
            return "\(selected) · \(L10n.text("Downloading")) \(progress.summary)"
        case .loading:
            return "\(selected) · \(L10n.text("Loading into memory…"))"
        case .retrying:
            return "\(selected) · \(L10n.text("Connection interrupted, retrying…"))"
        case .failed(let message):
            return message
        case .active: return L10n.text("Active")
        case .activeUntilReady: return L10n.text("Active until ready")
        case .downloaded: return L10n.text("Downloaded")
        case .idle: return ""
        }
    }

    // MARK: Storage

    private func shortName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    private func refreshStorage() async {
        let scanned: [ModelStorage.CachedModel]
        if let previewCachedModels {
            scanned = previewCachedModels
        } else {
            scanned = await ModelStorage.scan()
        }
        cachedModels = scanned
        storageUsed = Self.sizeLabel(scanned, empty: "No models downloaded")
    }

    private static func sizeLabel(_ models: [ModelStorage.CachedModel], empty: String) -> String {
        let total = models.reduce(Int64(0)) { $0 + $1.bytes }
        if total == 0 { return empty }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
}

/// A 4 pt progress track in the accent colour; a nil fraction draws the
/// empty track (bytes are flowing but the total is unknown).
struct ThinProgressBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                if let fraction {
                    Capsule()
                        .fill(VeloraBrand.accent)
                        .frame(width: max(4, proxy.size.width * min(max(fraction, 0), 1)))
                }
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded(.down)))%" } ?? "")
    }
}

// MARK: - Advanced

/// Advanced: meeting preferences, terminal cleanup, and the tools a power
/// user reaches for (settings file, CLI, logs, the Setup Assistant). Every
/// row here used to live somewhere more prominent. Updates live in General.
struct AdvancedSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @ObservedObject var coordinator: MeetingCoordinator
    let openSetupAssistant: () -> Void

    @State private var editingNotesPrompt = false

    var body: some View {
        SettingsScrollCanvas {
            SettingsColumnPair {
                meetingsCard
                diagnosticsCard
            } right: {
                retentionCard
                developerToolsCard
            }
        }
        .onAppear { model.refreshAgentIntegration() }
        .sheet(isPresented: $editingNotesPrompt) {
            MeetingNotesPromptEditor(model: model)
        }
    }

    private var meetingsCard: some View {
        GroupCard(
            header: L10n.text("Meetings"),
            footer: MeetingPreferenceRows.footer
        ) {
            MeetingPreferenceRows(model: model, coordinator: coordinator)
            GroupDivider()
            GroupRow(
                label: L10n.text("Notes prompt"),
                sub: L10n.text(model.meetingNotesPrompt.isEmpty ? "Using default guidance." : "Using custom prompt.")
            ) {
                Button(L10n.text("Edit…")) { editingNotesPrompt = true }
                    .buttonStyle(.capsule)
            }
        }
    }

    private var retentionCard: some View {
        GroupCard(header: L10n.text("Storage and retention")) {
            RetentionSettingsView(model: model)
        }
    }

    private var developerToolsCard: some View {
        GroupCard(
            header: L10n.text("Terminals and developer tools"),
            footer: "Export copies your preferences, shortcuts and speech model. History, recordings, dictionary and permissions stay on this Mac, and local agents open no network port."
        ) {
            SettingsToggleRow(
                title: "Smart cleanup in terminals",
                subtitle: "Prose is cleaned up. Short commands land exactly as heard.",
                isOn: $model.smartTerminal)
            GroupDivider()
            settingsFileRow
            GroupDivider()
            SettingsToggleRow(
                title: "Allow local CLI and agents",
                subtitle: "Expose an owner-only local control socket for scripts and agents.",
                isOn: $model.localAgentAccess)
            GroupDivider()
            AgentCapabilitySettingsView(enabled: model.localAgentAccess)
            if model.localAgentAccess {
                GroupDivider()
                agentIntegrationRow(
                    title: "Command-line tool",
                    detail: model.cliInstallPath ?? "Puts a “velora” command on your PATH.",
                    buttonTitle: model.cliInstallPath == nil ? "Install" : "Reinstall"
                ) { model.installCLITool() }
                GroupDivider()
                agentIntegrationRow(
                    title: "Agent skill",
                    detail: model.agentSkillInstalled
                        ? "Installed. Claude Code knows what it can ask Velora."
                        : "Teaches local agents (Claude Code) where to look and what they can ask.",
                    buttonTitle: model.agentSkillInstalled ? "Reinstall" : "Install"
                ) { model.installAgentSkill() }
                if let error = model.agentIntegrationError {
                    GroupDivider()
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(VeloraStatus.warningText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, VeloraSpacing.s)
                }
            }
        }
    }

    private var diagnosticsCard: some View {
        GroupCard(header: L10n.text("Diagnostics and setup")) {
            GroupRow(
                label: L10n.text("Engine logs"),
                sub: L10n.text("Open the local speech engine log folder in Finder.")
            ) {
                Button(L10n.text("Show in Finder")) { Self.revealEngineLog() }
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Setup Assistant"),
                sub: L10n.text("Re-check permissions, microphone input, and model setup.")
            ) {
                Button(L10n.text("Run Setup Assistant…"), action: openSetupAssistant)
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            SettingsDisclosureRow(title: "Recent support events") {
                ActivityView()
            }
        }
    }

    /// Export/Import plus the last result and the file's path.
    private var settingsFileRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupRow(
                label: L10n.text("Settings file"),
                sub: "~/.velora/settings.json"
            ) {
                HStack(spacing: VeloraSpacing.xs) {
                    Button(L10n.text("Export…")) { model.exportSettings() }
                        .buttonStyle(.capsule)
                    Button(L10n.text("Import…")) { model.importSettings() }
                        .buttonStyle(.capsule)
                }
            }
            if let result = model.settingsTransferResult {
                Group {
                    if result.hasPrefix("Import failed") || result.hasPrefix("Export failed") {
                        Label(result, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(VeloraStatus.warningText)
                    } else {
                        Label(result, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 14)
                .padding(.bottom, VeloraSpacing.s)
            }
        }
    }

    /// Title + status caption on the left, install action on the right.
    private func agentIntegrationRow(
        title: String, detail: String, buttonTitle: String, action: @escaping () -> Void
    ) -> some View {
        GroupRow(label: L10n.text(title), sub: L10n.text(detail)) {
            Button(L10n.text(buttonTitle), action: action)
                .buttonStyle(.capsule)
        }
    }

    /// Selects the engine log in Finder (falls back to the ~/.velora folder
    /// before the engine has written one).
    private static func revealEngineLog() {
        let log = AppConfig.veloraDirectory.appendingPathComponent("engine.log")
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log])
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([AppConfig.veloraDirectory])
    }
}

// MARK: - Shortcuts

/// Shortcuts: one grouped section per voice feature, in the Form idiom the
/// other tabs use. Each section opens with the feature's name and what it
/// does (its master toggle where it has one), then its shortcut. The Music
/// permission row appears only while the user can actually act on it: a
/// permanently "Allowed" status row is dead weight.
///
///     ┌──────────────────────────────────────────┐
///     │ Stream Typing                       (●)  │  toggle + caption
///     │ Your words appear at the cursor…         │
///     │ Shortcut                        [⌃][⇧][S]│
///     └──────────────────────────────────────────┘
///     Velora swaps in the polished text…          footer
struct ShortcutsSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @State private var musicPermission: NativeMediaPermission?
    @State private var requestingMusicPermission = false

    var body: some View {
        SettingsScrollCanvas {
            dictationHeroCard
            SettingsColumnPair {
                dictateAndSendCard
                streamTypingCard
                proofreadCard
            } right: {
                voiceEditCard
                actionModeCard
            }
        }
        .onAppear(perform: refreshMusicPermission)
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification
        )) { _ in
            refreshMusicPermission()
        }
    }

    // MARK: Dictation hero card

    private var dictationHeroCard: some View {
        GroupCard(
            header: L10n.text("Primary dictation"),
            headerLink: (L10n.text("Restore defaults"), { model.restoreDictationShortcutDefaults() }),
            footer: model.hotkeyMode == .hold ? "A quick tap locks recording on; tap again to finish." : nil
        ) {
            GroupRow(
                label: L10n.text("Dictation shortcut"),
                sub: L10n.text("Press your shortcut and speak, anywhere you can type. Esc cancels.")
            ) {
                HotkeyRecorderView(
                    hotkey: $model.hotkey, showsQuickPicks: false, feature: "Dictation")
            }
            GroupDivider()
            GroupRow(label: L10n.text("When pressed")) {
                Picker(L10n.text("When pressed"), selection: $model.hotkeyMode) {
                    ForEach(HotkeyMode.allCases) { mode in
                        Text(L10n.text(mode.displayName)).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Use a second dictation shortcut",
                subtitle: "Keep an alternate key handy for one-handed or external keyboards.",
                isOn: $model.secondDictationEnabled)
            if model.secondDictationEnabled {
                GroupDivider()
                shortcutCardRow(for: "Second dictation shortcut", hotkey: $model.secondDictationHotkey)
                if model.secondDictationConflict {
                    conflictLabel("Choose a shortcut that is not assigned to another feature.")
                }
            }
            if let error = model.dictationShortcutRestoreError {
                GroupDivider()
                conflictLabel(error)
            }
        }
    }

    // MARK: Voice mode cards (same monochrome symbol idiom as Home › Ways to talk)

    private var dictateAndSendCard: some View {
        let anySendEnabled = model.sendWhileRecordingEnabled || model.dictateAndSendEnabled
        return GroupCard(
            footer: "Mail, Outlook, and Superhuman paste as a draft without auto-sending. If focus moves, Velora copies instead."
        ) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(anySendEnabled ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Dictate & Send"))
                        .font(.system(size: 13, weight: .medium))
                    Text(L10n.text("Paste and immediately press Return — either by pressing a Send key mid-recording or using a dedicated shortcut."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: VeloraSpacing.s)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.m)
            GroupDivider()
            SettingsToggleRow(
                title: "Send while recording",
                subtitle: "Press during dictation to clean up, paste, and send what you've said so far while keeping the mic open for your next message. Swallowed while recording so it never types into your app.",
                isOn: $model.sendWhileRecordingEnabled)
            if model.sendWhileRecordingEnabled {
                GroupDivider()
                GroupRow(label: L10n.text("Send key during recording")) {
                    HotkeyRecorderView(
                        hotkey: $model.sendWhileRecordingHotkey,
                        showsQuickPicks: false,
                        feature: "Send while recording",
                        allowsBareTypingKey: true)
                }
                if model.sendWhileRecordingHotkeyConflict {
                    conflictLabel("Pick a different key than your dictation shortcut.")
                }
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Dedicated Dictate & Send shortcut",
                subtitle: "Hold to see your words live, then release to paste and send automatically.",
                isOn: $model.dictateAndSendEnabled)
            if model.dictateAndSendEnabled {
                GroupDivider()
                shortcutCardRow(for: "Dictate & Send", hotkey: $model.dictateAndSendHotkey)
                if model.dictateAndSendHotkeyConflict {
                    conflictLabel("Dictate & Send needs a shortcut of its own.")
                }
            }
            GroupDivider()
            GroupRow(label: L10n.text("Send with")) {
                Picker(L10n.text("Send with"), selection: $model.autoSendKey) {
                    ForEach(AutoSendKey.allCases) { key in
                        Text(L10n.text(key.title)).tag(key)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .disabled(!anySendEnabled)
            .opacity(anySendEnabled ? 1 : 0.5)
        }
    }

    private var streamTypingCard: some View {
        modeCard(
            title: "Stream Typing",
            symbol: "text.cursor",
            caption: "Your words appear at the cursor while you speak.",
            footer: "Velora swaps in the polished text when you finish. If you type or move the cursor, it stops and copies the final text instead.",
            isOn: $model.streamTypingEnabled,
            hotkey: $model.streamTypingHotkey,
            conflict: model.streamTypingHotkeyConflict ? "Stream Typing needs a shortcut of its own." : nil)
    }

    private var voiceEditCard: some View {
        modeCard(
            title: "Voice Edit",
            symbol: "wand.and.stars",
            caption: "Select text, press the shortcut, and say the change: \u{201C}make this more formal\u{201D}. \u{2318}Z undoes it.",
            isOn: $model.voiceEdit,
            hotkey: $model.editHotkey,
            conflict: model.editHotkeyConflict ? "Dictation and Voice Edit need different shortcuts." : nil)
    }

    private var proofreadCard: some View {
        modeCard(
            title: "Proofread",
            symbol: "text.badge.checkmark",
            caption: "Fix spelling and grammar in selected text, no microphone needed.",
            isOn: $model.proofreadEnabled,
            hotkey: $model.proofreadHotkey,
            conflict: model.proofreadHotkeyConflict ? "Proofread needs a shortcut of its own." : nil)
    }

    private var actionModeCard: some View {
        GroupCard(
            footer: "Action Mode needs Accessibility permission and runs entirely on this Mac."
        ) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(model.actionsEnabled ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: VeloraSpacing.s) {
                        Text(L10n.text("Action Mode"))
                            .font(.system(size: 13, weight: .medium))
                        ExperimentalBadge()
                    }
                    Text(L10n.text("Hold the shortcut and say what to do: \u{201C}message Priya on Slack that I\u{2019}m running late\u{201D}. Say \u{201C}draft\u{201D} to stop before it sends."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: VeloraSpacing.s)
                Toggle(L10n.text("Action Mode"), isOn: $model.actionsEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.m)
            GroupDivider()
            Group {
                shortcutCardRow(for: "Action Mode", hotkey: $model.actionHotkey)
                if model.actionHotkeyConflict {
                    conflictLabel("Action Mode needs a shortcut of its own.")
                }
                if CuaDriver.isInstalled {
                    GroupDivider()
                    SettingsToggleRow(
                        title: "Work in the background",
                        subtitle: "Velora works in the target app\u{2019}s window while yours stays in front.",
                        isOn: $model.backgroundActions)
                }
                GroupDivider()
                SettingsToggleRow(
                    title: "Shell & coding agent access",
                    subtitle: "Allow Action Mode to run safe /bin/zsh commands and control local coding agents (claude, codex, pi).",
                    isOn: $model.actionShellAccess)
                GroupDivider()
                GroupRow(
                    label: L10n.text("Action planner"),
                    sub: L10n.text("Runs on-device by default. Optional CLI planners use your installed local CLI.")
                ) {
                    CapsuleOptionMenu(
                        L10n.text("Action planner"),
                        value: Self.actionBrainTitle(for: model.actionBrainBackend),
                        selection: $model.actionBrainBackend,
                        items: [
                            CapsuleMenuItem("local", title: L10n.text("On-device MLX (Default)")),
                            CapsuleMenuItem("claude", title: "Claude CLI"),
                            CapsuleMenuItem("codex", title: "Codex CLI"),
                            CapsuleMenuItem("pi", title: "Pi CLI"),
                        ]
                    )
                }
                musicPermissionRow
            }
            .disabled(!model.actionsEnabled)
            .opacity(model.actionsEnabled ? 1 : 0.5)
        }
    }

    private static func actionBrainTitle(for backend: String) -> String {
        switch backend.lowercased() {
        case "claude": return "Claude CLI"
        case "codex": return "Codex CLI"
        case "pi": return "Pi CLI"
        default: return L10n.text("On-device MLX (Default)")
        }
    }

    private func modeCard(
        title: String,
        symbol: String,
        caption: String,
        footer: String? = nil,
        isOn: Binding<Bool>,
        hotkey: Binding<Hotkey>,
        conflict: String?
    ) -> some View {
        GroupCard(footer: footer) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isOn.wrappedValue ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text(title))
                        .font(.system(size: 13, weight: .medium))
                    Text(L10n.text(caption))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: VeloraSpacing.s)
                Toggle(L10n.text(title), isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.m)
            GroupDivider()
            Group {
                shortcutCardRow(for: title, hotkey: hotkey)
                if let conflict {
                    conflictLabel(conflict)
                }
            }
            .disabled(!isOn.wrappedValue)
            .opacity(isOn.wrappedValue ? 1 : 0.5)
        }
    }

    @ViewBuilder
    private var musicPermissionRow: some View {
        let actionable: [NativeMediaPermission?] = [.needsConsent, .denied, .unavailable]
        if actionable.contains(musicPermission) {
            GroupDivider()
            GroupRow(
                label: L10n.text("Music control"),
                sub: L10n.text("Allow once to play or pause Music without bringing it forward.")
            ) {
                switch musicPermission {
                case .needsConsent:
                    Button(requestingMusicPermission ? "Waiting…" : "Allow…",
                           action: requestMusicPermission)
                        .buttonStyle(.capsule)
                        .disabled(requestingMusicPermission)
                case .denied:
                    Button(L10n.text("Open Settings")) {
                        Permissions.openAutomationSettings()
                    }
                    .buttonStyle(.capsule)
                default:
                    Text(L10n.text("Open Music, then return here"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Shared rows

    private func shortcutCardRow(for feature: String, hotkey: Binding<Hotkey>) -> some View {
        GroupRow(label: L10n.text("Shortcut")) {
            HotkeyRecorderView(hotkey: hotkey, showsQuickPicks: false, feature: feature)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.format("%@ shortcut", L10n.text(feature)))
    }

    private func conflictLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(VeloraStatus.warningText)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
    }

    private func refreshMusicPermission() {
        NativeMediaAutomation.shared.readMusicPermission { permission in
            musicPermission = permission
        }
    }

    private func requestMusicPermission() {
        requestingMusicPermission = true
        NativeMediaAutomation.shared.requestMusicPermission { permission in
            musicPermission = permission
            requestingMusicPermission = false
        }
    }
}

// MARK: - About

struct AboutSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel

    private var version: String { VeloraAppInfo.shortVersion }

    private var build: String? { VeloraAppInfo.buildNumber }

    /// The real bundled app icon — the About pane must show exactly what sits
    /// in the Dock/Finder, not an SF Symbol stand-in.
    private var appIcon: NSImage { VeloraAppInfo.icon }

    var body: some View {
        VStack(spacing: VeloraSpacing.m) {
            Spacer(minLength: VeloraSpacing.xl)
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 108, height: 108)
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
            Text(L10n.text("Velora"))
                .font(.title2.weight(.semibold))
            Text(build.map { "Version \(version) (\($0))" } ?? "Version \(version)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(L10n.text("Open-source, local-first dictation.\nYour voice never leaves this Mac."))
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            UpdateActionRow(model: model, checkLabel: "Check for Updates")
                .padding(.top, VeloraSpacing.xs)

            // Email Support is a text link like the ones below: a prominent
            // button here outranked the update action and used a second
            // primary style (the Update window uses `.primaryCapsule`).
            if let supportURL = VeloraLinks.supportEmailURL {
                Link("Email Support", destination: supportURL)
                    .accessibilityHint("Opens a new support email to \(VeloraLinks.supportEmailAddress)")
                    .padding(.top, VeloraSpacing.xs)
            }

            HStack(spacing: VeloraSpacing.l) {
                link("Website", VeloraLinks.websiteURL)
                link("GitHub", VeloraLinks.repositoryURL)
                link("Star Velora", VeloraLinks.starURL)
                link("Report an Issue", VeloraLinks.issuesURL)
            }
            .padding(.top, VeloraSpacing.xs)

            Spacer()

            Text(L10n.text("Built with mlx-audio, parakeet-mlx, mlx-whisper, and mlx-lm."))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.bottom, VeloraSpacing.l)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Link that quietly renders nothing if a destination cannot be formed.
    @ViewBuilder
    private func link(_ title: String, _ url: URL?) -> some View {
        if let url {
            Link(title, destination: url)
        }
    }
}
