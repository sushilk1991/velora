import SwiftUI

/// Bundle identity shared by the sidebar header and the About pane — one
/// source for the marketing version, build number, and the real app icon.
enum VeloraAppInfo {
    static var shortVersion: String {
        versionOverride
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.1.0"
    }

    /// Set only by the snapshot harnesses: a bare `swift build` binary
    /// embeds the checked-in `Resources/Info.plist`, which `make-app.sh`
    /// re-stamps from `VERSION` for the bundled app, so its renders would
    /// otherwise show a stale number. Nothing in the shipped app sets it.
    static var versionOverride: String?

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
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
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
                .foregroundStyle(VeloraPanel.ink3)
                .accessibilityHidden(true)
            TextField(
                "", text: $query,
                prompt: Text(L10n.text(prompt)).foregroundStyle(VeloraPanel.ink3)
            )
                .textFieldStyle(.plain)
                .accessibilityLabel(L10n.text(accessibilityLabel ?? prompt))
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeloraPanel.ink3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("Clear search"))
            }
        }
        .padding(.horizontal, VeloraSpacing.s)
        .frame(height: 28)
        .veloraWell()
    }
}

// MARK: - One page

/// The page's sections, in reading order. The shell and the menus deep-link
/// to one by case.
enum SettingsSection: String, CaseIterable, Identifiable {
    case shortcuts, microphone, models, output, permissions, updates, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shortcuts: return L10n.text("Shortcuts")
        case .microphone: return L10n.text("Microphone & sound")
        case .models: return L10n.text("Language & models")
        case .output: return L10n.text("Output")
        case .permissions: return L10n.text("Permissions")
        case .updates: return L10n.text("General")
        case .advanced: return L10n.text("Advanced")
        }
    }
}

/// Settings as one scrolling page, no tabs: cards under the pane title, up to
/// 860 pt wide, in the order of `SettingsSection`. Setting `scrollTarget`
/// scrolls to that section (and opens Advanced for it); the page clears it
/// once it has.
struct SettingsPage: View {
    @ObservedObject var model: SettingsModel
    @Binding var scrollTarget: SettingsSection?
    let openSetupAssistant: () -> Void
    @State private var advancedExpanded = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                SettingsPageContent(
                    model: model, advancedExpanded: $advancedExpanded,
                    openSetupAssistant: openSetupAssistant)
                    .padding(.bottom, VeloraSpacing.xl)
                    .background(OverlayScrollStyle())
            }
            .onAppear { scroll(to: scrollTarget, proxy) }
            .onChange(of: scrollTarget) { _, target in scroll(to: target, proxy) }
        }
    }

    private func scroll(to target: SettingsSection?, _ proxy: ScrollViewProxy) {
        guard let target else { return }
        if target == .advanced { advancedExpanded = true }
        // After the layout that opens Advanced has happened.
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .top)
            scrollTarget = nil
        }
    }
}

/// The page's cards, leading-aligned under the pane title and up to 860 pt
/// wide. Separate from the scroll view so the snapshot harness can draw it
/// at full height.
struct SettingsPageContent: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @Binding var advancedExpanded: Bool
    let openSetupAssistant: () -> Void
    var sections: [SettingsSection] = SettingsSection.allCases

    static let columnWidth: CGFloat = 860
    static let sectionGap: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: Self.sectionGap) {
            ForEach(sections) { section in
                switch section {
                case .shortcuts: ShortcutsSettingsSection(model: model).id(section)
                case .microphone: MicrophoneSettingsSection(model: model).id(section)
                case .models: ModelSettingsView(model: model).id(section)
                case .output: OutputSettingsSection(model: model).id(section)
                case .permissions: PermissionsCard().id(section)
                case .updates: GeneralSettingsSection(model: model).id(section)
                case .advanced:
                    AdvancedSettingsView(
                        model: model, expanded: $advancedExpanded,
                        openSetupAssistant: openSetupAssistant)
                        .id(section)
                }
            }
        }
        .frame(maxWidth: Self.columnWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shortcuts

/// One row per feature: name, one-line hint, recorder. A recorder is the
/// switch: clearing a feature's shortcut turns the feature off, recording one
/// turns it on. Keyboard language rules stay here, compact.

/// Which stored-on shortcuts get a row. Dictate and send is a normal
/// shortcut (on by default); the second dictation shortcut is the older one
/// that no longer has a page of its own. Both fire while stored on.
struct ShortcutRowsShown: Equatable {
    var dictateAndSend: Bool
    var secondDictation: Bool
}

struct ShortcutsSettingsSection: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    /// Fixed per appearance, so clearing a recorder does not pull its row
    /// out from under the pointer; it goes on the next appearance.
    @State private var shown: ShortcutRowsShown

    init(model: SettingsModel) {
        self.model = model
        _shown = State(initialValue: Self.rowsShown(model))
    }

    private static func rowsShown(_ model: SettingsModel) -> ShortcutRowsShown {
        ShortcutRowsShown(
            dictateAndSend: model.dictateAndSendEnabled,
            secondDictation: model.secondDictationEnabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPageContent.sectionGap) {
            GroupCard(
                header: L10n.text("Shortcuts"),
                headerCaption: L10n.text("Clear a shortcut to turn the feature off"),
                footer: "Each mode can have its own shortcut in Modes."
            ) {
                dictationRow
                GroupDivider()
                GroupRow(
                    label: L10n.text("When pressed"),
                    sub: model.hotkeyMode == .hold
                        ? L10n.text("A quick tap locks recording on; tap again to finish.") : nil
                ) {
                    VeloraSegmented(
                        L10n.text("When pressed"), selection: $model.hotkeyMode,
                        options: HotkeyMode.allCases.map { ($0, L10n.text($0.displayName)) })
                }
                GroupDivider()
                ShortcutRow(
                    title: "Voice Edit",
                    hint: "Select text, press it, and say the change.",
                    hotkey: $model.editHotkey, isOn: $model.voiceEdit,
                    conflict: model.editHotkeyConflict
                        ? "Dictation and Voice Edit need different shortcuts." : nil)
                GroupDivider()
                ShortcutRow(
                    title: "Proofread",
                    hint: "Fix spelling and grammar in selected text.",
                    hotkey: $model.proofreadHotkey, isOn: $model.proofreadEnabled,
                    conflict: model.proofreadHotkeyConflict
                        ? "Proofread needs a shortcut of its own." : nil)
                GroupDivider()
                ShortcutRow(
                    title: "Stream Typing",
                    hint: "Your words appear at the cursor while you speak.",
                    hotkey: $model.streamTypingHotkey, isOn: $model.streamTypingEnabled,
                    conflict: model.streamTypingHotkeyConflict
                        ? "Stream Typing needs a shortcut of its own." : nil)
                GroupDivider()
                ShortcutRow(
                    title: "Action Mode",
                    badge: true,
                    hint: "Say what to do: \u{201C}message Priya that I\u{2019}m late\u{201D}.",
                    hotkey: $model.actionHotkey, isOn: $model.actionsEnabled,
                    conflict: model.actionHotkeyConflict
                        ? "Action Mode needs a shortcut of its own." : nil)
                GroupDivider()
                ShortcutRow(
                    title: "Send while recording",
                    hint: "Sends what you have said so far; the mic stays open.",
                    hotkey: $model.sendWhileRecordingHotkey, isOn: $model.sendWhileRecordingEnabled,
                    allowsBareTypingKey: true,
                    conflict: model.sendWhileRecordingHotkeyConflict
                        ? "Pick a different key than your dictation shortcut." : nil)
                if shown.dictateAndSend {
                    GroupDivider()
                    ShortcutRow(
                        title: "Dictate and send",
                        hint: "Dictates, then presses your send key.",
                        hotkey: $model.dictateAndSendHotkey, isOn: $model.dictateAndSendEnabled,
                        conflict: model.dictateAndSendHotkeyConflict
                            ? "Pick a shortcut no other feature uses." : nil)
                }
                GroupDivider()
                GroupRow(label: L10n.text("Send with")) {
                    VeloraSegmented(
                        L10n.text("Send with"), selection: $model.autoSendKey,
                        options: AutoSendKey.allCases.map { ($0, L10n.text($0.title)) })
                }
                .disabled(!anySendEnabled)
                .opacity(anySendEnabled ? 1 : 0.5)
                if shown.secondDictation {
                    GroupDivider()
                    ShortcutRow(
                        title: "Second dictation shortcut",
                        hint: "Older shortcut. Each mode can now have its own in Modes.",
                        hotkey: $model.secondDictationHotkey, isOn: $model.secondDictationEnabled,
                        conflict: model.secondDictationConflict
                            ? "Choose a shortcut that is not assigned to another feature." : nil)
                }
            }
            KeyboardRoutingSettingsView(model: model)
        }
        .onAppear { shown = Self.rowsShown(model) }
    }

    private var anySendEnabled: Bool {
        model.sendWhileRecordingEnabled || model.dictateAndSendEnabled
    }

    private var dictationRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Dictation")).font(.system(size: 13, weight: .medium))
                    Text(L10n.text("Speak anywhere you can type. Esc cancels."))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                }
                Spacer(minLength: VeloraSpacing.s)
                if model.hotkey != .rightOption {
                    Button(L10n.text("Reset")) { model.restoreDictationShortcutDefaults() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraBrand.link)
                        .help(L10n.text("Back to Right Option, hold to talk."))
                }
                HotkeyRecorderView(hotkey: $model.hotkey, showsQuickPicks: false, feature: "Dictation")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.s)
            .frame(minHeight: 44)
            if let error = model.dictationShortcutRestoreError { conflictLine(error) }
        }
    }
}

private func conflictLine(_ text: String) -> some View {
    Label(L10n.text(text), systemImage: "exclamationmark.triangle.fill")
        .font(.caption)
        .foregroundStyle(VeloraStatus.warningText)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
}

/// A shortcut row whose recorder is also the feature's switch.
private struct ShortcutRow: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let title: String
    var badge = false
    let hint: String
    @Binding var hotkey: Hotkey
    @Binding var isOn: Bool
    var allowsBareTypingKey = false
    var conflict: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: VeloraSpacing.s) {
                        Text(L10n.text(title)).font(.system(size: 13, weight: .medium))
                        if badge { VeloraTag(L10n.text("EXPERIMENTAL"), tone: .warm) }
                    }
                    Text(L10n.text(hint))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: VeloraSpacing.s)
                HotkeyRecorderView(
                    hotkey: Binding(
                        get: { hotkey },
                        set: { recorded in
                            hotkey = recorded
                            // The model reverts a colliding key; only a key
                            // that stuck turns the feature on.
                            if hotkey == recorded { isOn = true }
                        }),
                    showsQuickPicks: false, feature: title,
                    allowsBareTypingKey: allowsBareTypingKey,
                    isSet: isOn, onClear: { isOn = false })
            }
            .padding(.horizontal, 14)
            .padding(.vertical, VeloraSpacing.s)
            .frame(minHeight: 44)
            if let conflict { conflictLine(conflict) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.format("%@ shortcut", L10n.text(title)))
    }
}

// MARK: - Microphone & sound

/// What the sounds menu offers: nothing, or one of the three sets.
private enum SoundChoice: Hashable {
    case off
    case set(SoundSet)

    init(enabled: Bool, set: SoundSet) { self = enabled ? .set(set) : .off }

    var title: String {
        switch self {
        case .off: return L10n.text("Off")
        case .set(let set): return set.title
        }
    }

    static let all: [SoundChoice] = [.off] + SoundSet.allCases.map { .set($0) }
}

struct MicrophoneSettingsSection: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @StateObject private var level = OnboardingMicLevelMonitor()
    @State private var sounds = SoundPlayer()
    @State private var devices: [AudioInputDevices.Device] = []
    @State private var micGranted = Permissions.microphoneGranted
    @State private var testing = false

    var body: some View {
        GroupCard(header: L10n.text("Microphone & sound")) {
            GroupRow(label: L10n.text("Microphone"), sub: ladderLine) {
                CapsuleOptionMenu(
                    L10n.text("Microphone"),
                    value: selectedMicrophoneName,
                    selection: $model.inputDeviceUID,
                    items: microphoneMenuItems)
            }
            GroupDivider()
            levelRow
            GroupDivider()
            soundWhileRecordingRow
            GroupDivider()
            GroupRow(label: L10n.text("Sounds")) {
                CapsuleOptionMenu(
                    L10n.text("Sounds"),
                    value: soundChoice.wrappedValue.title,
                    selection: soundChoice,
                    items: SoundChoice.all.map { CapsuleMenuItem($0, title: $0.title) })
            }
            if model.soundsEnabled {
                GroupDivider()
                GroupRow(label: L10n.text("Volume")) {
                    HStack(spacing: VeloraSpacing.s) {
                        Slider(value: $model.soundVolume, in: 0...100)
                            .frame(width: 140)
                            .accessibilityLabel(L10n.text("Sound volume"))
                        Text("\(Int(model.soundVolume.rounded()))%")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(VeloraPanel.ink3)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
                GroupDivider()
                GroupRow(
                    label: L10n.text("Release tick"),
                    sub: L10n.text("The instant you let go of the shortcut.")
                ) {
                    Button {
                        sounds.play(.preStop, preview: true)
                    } label: {
                        Label(L10n.text("Preview"), systemImage: "play.fill")
                    }
                    .buttonStyle(.capsule)
                }
            }
        }
        .onAppear {
            AudioInputDevices.beginObserving()
            devices = AudioInputDevices.displayList()
            micGranted = Permissions.microphoneGranted
        }
        .onDisappear { stopTest() }
        .onReceive(NotificationCenter.default.publisher(for: .veloraAudioInputDevicesChanged)) { _ in
            devices = AudioInputDevices.displayList()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            micGranted = Permissions.microphoneGranted
        }
    }

    // MARK: Microphone

    private var selectedMicrophoneName: String {
        guard let uid = model.inputDeviceUID else { return L10n.text("System Default") }
        return devices.first(where: { $0.uid == uid })?.name
            ?? L10n.text("Chosen Microphone (Not Connected)")
    }

    private var microphoneMenuItems: [CapsuleMenuItem<String?>] {
        var items: [CapsuleMenuItem<String?>] = [
            CapsuleMenuItem(nil, title: L10n.text("System Default")),
        ]
        items.append(contentsOf: devices.map { CapsuleMenuItem(Optional($0.uid), title: $0.name) })
        if let uid = model.inputDeviceUID, !devices.contains(where: { $0.uid == uid }) {
            items.append(CapsuleMenuItem(
                Optional(uid), title: L10n.text("Chosen Microphone (Not Connected)"),
                separatorBefore: true))
        }
        return items
    }

    /// Which microphone Velora will really open, and why: the ladder's answer
    /// in one line, so a silent fallback is never a mystery.
    private var ladderLine: String {
        let line = OnboardingMicDiagnostic.line(OnboardingMicDiagnostic.Input(
            accessGranted: micGranted,
            accessDenied: Permissions.microphoneDenied,
            devices: devices,
            chosenUID: model.inputDeviceUID,
            systemDefaultUID: AudioInputDevices.systemDefaultUID(),
            lastUsedUID: AppConfig.shared.inputDeviceLastUID,
            recentUIDs: AppConfig.shared.recentInputDeviceUIDs,
            excludedUIDs: AppConfig.shared.excludedInputDeviceUIDs))
        return line.hint ?? line.text
    }

    private var levelRow: some View {
        GroupRow(
            label: L10n.text("Input level"),
            sub: level.failure ?? (micGranted ? nil : L10n.text("Allow the microphone first."))
        ) {
            HStack(spacing: VeloraSpacing.m) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(VeloraPanel.selection)
                        if level.level > 0.01 {
                            Capsule().fill(VeloraBrand.accent)
                                .frame(width: proxy.size.width * level.level)
                        }
                    }
                }
                .frame(width: 140, height: 6)
                .opacity(testing ? 1 : 0.45)
                .animation(VeloraMotion.quick, value: level.level)
                .accessibilityElement()
                .accessibilityLabel(L10n.text("Microphone level"))
                .accessibilityValue("\(Int((level.level * 100).rounded()))%")
                Button(L10n.text(testing ? "Stop" : "Test")) {
                    testing ? stopTest() : startTest()
                }
                .buttonStyle(.capsule)
                .disabled(!micGranted)
            }
        }
    }

    private func startTest() {
        testing = true
        level.start()
    }

    private func stopTest() {
        testing = false
        level.stop()
    }

    // MARK: Sound while recording

    private var effectiveSoundWhileRecording: SoundWhileRecording {
        if model.soundWhileRecording == .muffle && !SoundWhileRecording.supportsMuffle {
            return .lower
        }
        return model.soundWhileRecording
    }

    private var soundWhileRecordingRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupRow(
                label: L10n.text("Other audio while recording"),
                sub: L10n.text(effectiveSoundWhileRecording.subtitle)
            ) {
                CapsuleOptionMenu(
                    L10n.text("Other audio while recording"),
                    value: L10n.text(effectiveSoundWhileRecording.title),
                    selection: $model.soundWhileRecording,
                    items: SoundWhileRecording.availableCases.map {
                        CapsuleMenuItem($0, title: L10n.text($0.title))
                    })
            }
            if effectiveSoundWhileRecording == .muffle && model.muffleNeedsSystemAudioPermission {
                HStack(spacing: VeloraSpacing.s) {
                    Text(L10n.text("System Audio Recording is off \u{2014} using Lower until allowed."))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraStatus.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: VeloraSpacing.xs)
                    Button(L10n.text("Open System Settings")) {
                        Permissions.openSettings(for: .systemAudio)
                    }
                    .buttonStyle(.capsule)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, VeloraSpacing.s)
            }
        }
    }

    // MARK: Sounds

    /// One menu for the sound set, with Off as an item. Choosing a set plays
    /// it, so there is nothing to preview first.
    private var soundChoice: Binding<SoundChoice> {
        Binding(
            get: { SoundChoice(enabled: model.soundsEnabled, set: model.soundSet) },
            set: { choice in
                switch choice {
                case .off:
                    model.soundsEnabled = false
                case .set(let set):
                    model.soundsEnabled = true
                    model.soundSet = set
                    sounds.play(.start, preview: true)
                }
            })
    }
}

// MARK: - Output, Meetings, HUD, Privacy & storage

struct OutputSettingsSection: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel

    /// Languages written in Latin letters already; the romanise switch is
    /// for the rest, and for Auto-detect, which can land on any of them.
    private static let latinLanguages: Set<String> = ["en", "es", "fr", "pt", "de", "it"]

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPageContent.sectionGap) {
            GroupCard(header: L10n.text("Output")) {
                GroupRow(
                    label: L10n.text("Result"),
                    sub: L10n.text("If inserting fails, your words stay on the clipboard.")
                ) {
                    CapsuleOptionMenu(
                        L10n.text("Result"),
                        value: L10n.text(model.dictationDelivery.title),
                        selection: $model.dictationDelivery,
                        items: DictationDelivery.allCases.map {
                            CapsuleMenuItem($0, title: L10n.text($0.title))
                        })
                }
                GroupDivider()
                SettingsToggleRow(
                    title: "Voice commands",
                    subtitle: "\u{201C}Scratch that\u{201D} undoes, \u{201C}new line\u{201D} presses Return.",
                    isOn: $model.voiceCommands)
                if !Self.latinLanguages.contains(model.language) {
                    GroupDivider()
                    SettingsToggleRow(
                        title: "Write other languages in English letters",
                        subtitle: "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947} becomes \u{201C}namaste\u{201D}.",
                        isOn: $model.romanizeOutput)
                }
            }
            GroupCard(
                header: L10n.text("Meetings"),
                footer: "More meeting options are in the Meetings pane."
            ) {
                SettingsToggleRow(
                    title: "Speaker separation",
                    subtitle: "Labels Me and Them. Runs on this Mac; ~46 MB the first time.",
                    isOn: $model.meetingDiarization)
            }
            GroupCard(header: L10n.text("HUD")) {
                GroupRow(label: L10n.text("Show pill")) {
                    CapsuleOptionMenu(
                        L10n.text("Show pill"),
                        value: L10n.text(pillVisibility.wrappedValue.title),
                        selection: pillVisibility,
                        items: PillVisibility.allCases.map {
                            CapsuleMenuItem($0, title: L10n.text($0.title))
                        })
                }
                GroupDivider()
                GroupRow(
                    label: L10n.text("Recording view"),
                    sub: L10n.text("Live Card shows your current line while speaking.")
                ) {
                    VeloraSegmented(
                        L10n.text("Recording view"), selection: $model.showLiveWords,
                        options: [(false, L10n.text("Compact Pill")), (true, L10n.text("Live Card"))])
                }
            }
            PrivacyStorageCard(model: model)
        }
    }

    /// The one pill picker over `hud.visible` + `hud.alwaysVisible`.
    private var pillVisibility: Binding<PillVisibility> {
        Binding(
            get: { PillVisibility(visible: model.hudVisible, alwaysVisible: model.hudAlwaysVisible) },
            set: { choice in
                model.hudAlwaysVisible = choice.alwaysVisible(keeping: model.hudAlwaysVisible)
                model.hudVisible = choice.visible
            })
    }
}

// MARK: - General

/// Theme, login item and the update controls in one card.
struct GeneralSettingsSection: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel

    var body: some View {
        GroupCard(header: L10n.text("General")) {
            GroupRow(label: L10n.text("Theme")) {
                VeloraSegmented(
                    L10n.text("Theme"), selection: $model.appearance,
                    options: [
                        ("system", L10n.text("System")), ("light", L10n.text("Light")),
                        ("dark", L10n.text("Dark")),
                    ])
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Launch Velora at login",
                subtitle: "Start quietly in the menu bar when you sign in.",
                isOn: $model.launchAtLogin)
            GroupDivider()
            GroupRow(
                label: L10n.format("Version %@", VeloraAppInfo.shortVersion),
                sub: model.updateCheckStatus
            ) {
                UpdateActionRow(model: model, checkStatusPlacement: .caller)
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            SettingsToggleRow(
                title: "Update automatically",
                subtitle: "Downloads and installs new versions in the background.",
                isOn: automaticUpdates)
        }
    }

    /// Checking and installing are one decision. Turning it off stops the
    /// installs but keeps the daily check, so the sidebar still says when a
    /// version is waiting.
    private var automaticUpdates: Binding<Bool> {
        Binding(
            get: { model.updateChecks && model.autoInstallUpdates },
            set: { on in
                if on { model.updateChecks = true }
                model.autoInstallUpdates = on
            })
    }
}

/// Update controls mirroring the updater's state with the shared
/// `UpdateCopy` vocabulary: check → download progress → verify → restart.
/// Failures show the reason and keep both Try Again and Check Now within
/// reach. Shared by Settings › General and the About window.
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
