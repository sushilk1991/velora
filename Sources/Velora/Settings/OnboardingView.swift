import Combine
import Foundation
import SwiftUI

/// Only adopted speech gates the first dictation; optional writing work does not.
struct OnboardingSetupState: Equatable {
    let isComplete: Bool
    let status: String?
    let fraction: Double?

    var canTryIt: Bool { isComplete }
    var progressFraction: Double? { fraction.map { min(0.99, max(0, $0)) } }
    var primaryActionTitle: String {
        canTryIt ? L10n.text("Finish") : L10n.text("Continue in the Background")
    }
}

/// Onboarding state: current step, live permission status (polled — the
/// self-updating grant flip is the premium moment, design brief §4.2), and
/// try-it completion.
final class OnboardingModel: ObservableObject {
    /// Welcome carries the privacy promise; setup asks the two model
    /// questions. Permission steps stay one per grant: each polls its own
    /// switch, and the app reopens setup at the first one missing.
    enum Step: Int, CaseIterable {
        case welcome, setup, microphone, inputMonitoring, accessibility, hotkey, tryIt
    }

    /// Dictation language choice ("english" / "multilingual"). A fresh
    /// install starts on multilingual so mixed-language dictation works out
    /// of the box; a re-run shows the current setting.
    @Published var languageScope: String = "multilingual"
    /// LFM3 Fast on every fresh install; a re-run shows the current answer.
    @Published var smartWriting: SmartWritingChoice = .fast
    /// The answer the step opened with. An unchanged answer on a re-run
    /// keeps the exact writing model already in use.
    private let initialSmartWriting: SmartWritingChoice
    /// The composition root starts acquisition only after this answer lands.
    var onSpeechModelChosen: ((String) -> Void)?
    private var languageChoiceCommitted = false

    let downloads: DownloadState
    private var downloadObserver: AnyCancellable?
    @Published private var speechReady = false
    @Published var step: Step = .welcome
    @Published var microphoneGranted = Permissions.microphoneGranted
    @Published var microphoneDenied = Permissions.microphoneDenied
    @Published var inputMonitoringGranted = Permissions.inputMonitoringGranted
    @Published var accessibilityGranted = Permissions.accessibilityGranted
    @Published var dictationSucceeded = false
    /// First-run setup status ("Downloading the speech model (1.6 GB): 42%").
    /// The try-it step shows a progress card instead of a dead text field
    /// while models download.
    @Published var setupStatus: String? = EngineSupervisor.lastLoadingStatus
    @Published var setupFraction: Double? = EngineSupervisor.lastLoadingFraction
    @Published var setupComplete = EngineSupervisor.lastSetupComplete
    @Published var tryItText = ""
    @Published var hotkey = AppConfig.shared.hotkey {
        didSet {
            guard hotkey != oldValue else { return }
            AppConfig.shared.hotkey = hotkey
            NotificationCenter.default.post(name: .veloraHotkeyChanged, object: nil)
        }
    }

    /// Set by the window controller; dismisses the window.
    var onFinish: (() -> Void)?

    private var pollTimer: AnyCancellable?
    private var insertedObserver: NSObjectProtocol?
    private var loadingObserver: NSObjectProtocol?
    private var setupObserver: NSObjectProtocol?

    var setupState: OnboardingSetupState {
        OnboardingSetupState(
            isComplete: speechReady,
            status: setupStatus,
            fraction: setupFraction)
    }

    /// The settle gate's clock. `Date()` in the app; the selftest steps its
    /// own, so the gate doesn't depend on how loaded the machine is.
    private let now: () -> Date

    /// Config store the setup answers land in. Injected, with the download
    /// state, so the selftest can drive the real flow without touching
    /// `~/.velora` or depending on which engine an earlier test connected.
    private let appConfig: AppConfig

    init(now: @escaping () -> Date = Date.init, config: AppConfig = .shared,
         downloads: DownloadState? = nil) {
        self.now = now
        self.appConfig = config
        let preserved = config.onboardingComplete || config.preservesSetupModelChoice
        _languageScope = Published(initialValue: preserved ? config.languageScope : "multilingual")
        let writing: SmartWritingChoice = preserved
            ? SmartWritingChoice(
                cleanupEnabled: config.cleanupEnabled, cleanupModel: config.cleanupModel,
                legacyNativeCleanup: config.legacyNativeCleanupEnabled)
            : .fast
        initialSmartWriting = writing
        _smartWriting = Published(initialValue: writing)
        self.downloads = downloads ?? EngineSupervisor.latestDownloads ?? DownloadState()
        speechReady = self.downloads.speechReady
        downloadObserver = self.downloads.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.speechReady = self.downloads.speechReady
            }
        }
        // 1 s live-poll: cards flip to granted with no "I did it" button.
        pollTimer = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refreshPermissions() }

        insertedObserver = NotificationCenter.default.addObserver(
            forName: .veloraDictationInserted, object: nil, queue: .main
        ) { [weak self] _ in
            self?.dictationSucceeded = true
        }

        loadingObserver = NotificationCenter.default.addObserver(
            forName: .veloraEngineLoading, object: nil, queue: .main
        ) { [weak self] note in
            self?.setupStatus = note.userInfo?["status"] as? String
            self?.setupFraction = note.userInfo?["fraction"] as? Double
        }

        setupObserver = NotificationCenter.default.addObserver(
            forName: .veloraEngineSetupChanged, object: nil, queue: .main
        ) { [weak self] note in
            self?.setupComplete = note.userInfo?["complete"] as? Bool ?? false
        }
    }

    deinit {
        if let insertedObserver {
            NotificationCenter.default.removeObserver(insertedObserver)
        }
        if let loadingObserver {
            NotificationCenter.default.removeObserver(loadingObserver)
        }
        if let setupObserver {
            NotificationCenter.default.removeObserver(setupObserver)
        }
    }

    func refreshPermissions() {
        microphoneGranted = Permissions.microphoneGranted
        microphoneDenied = Permissions.microphoneDenied

        let inputMonitoringNow = Permissions.inputMonitoringGranted
        if inputMonitoringNow, !inputMonitoringGranted {
            // The hotkey tap is starved until this grant lands; reinstall it
            // the instant the user flips the switch, no relaunch needed.
            veloraLog("Velora: input monitoring granted during onboarding — reinstalling hotkey")
            NotificationCenter.default.post(name: .veloraAccessibilityGranted, object: nil)
        }
        inputMonitoringGranted = inputMonitoringNow

        let accessibilityNow = Permissions.accessibilityGranted
        if accessibilityNow, !accessibilityGranted {
            // Event taps created before the grant stay dead; tell the app to
            // reinstall the hotkey monitor immediately.
            veloraLog("Velora: accessibility granted during onboarding")
            NotificationCenter.default.post(name: .veloraAccessibilityGranted, object: nil)
        }
        accessibilityGranted = accessibilityNow
    }

    func advance() {
        if step == .setup { commitLanguageChoice() }
        guard let next = Step(rawValue: step.rawValue + 1) else {
            onFinish?()
            return
        }
        stepShownAt = now()
        withAnimation(VeloraMotion.springSlow) {
            step = next
        }
    }

    /// A press this soon after a step appears is dropped: a double Return
    /// (or double click) must not skip the step the first press revealed.
    /// About the length of the step's push transition.
    static let stepSettleInterval: TimeInterval = 0.5
    /// When the current step appeared; `advance` stamps it.
    private var stepShownAt = Date.distantPast

    /// Whether a step's primary button may move on. Permission steps wait
    /// for their grant; Skip is the way past a missing one.
    func canContinue(from step: Step) -> Bool {
        switch step {
        case .microphone:
            return microphoneGranted
        case .inputMonitoring:
            return inputMonitoringGranted
        case .accessibility:
            return accessibilityGranted
        default:
            return true
        }
    }

    /// The primary button's action (Get Started, Continue). One press moves
    /// one step:
    ///
    ///     Return ↓ ─ advance ─ repeat, repeat… (held: dropped)
    ///     Return ↓ ─ advance ─ Return ↓ < 0.5 s (double: dropped)
    func pressContinue(isRepeat: Bool) {
        guard isSettled(isRepeat: isRepeat) else { return }
        guard canContinue(from: step) else { return }
        advance()
    }

    /// Skip moves one step past any missing grant, and finishes on try-it
    /// (the last step, where `advance` calls `onFinish`). It waits out the
    /// same gate as Continue: Skip stays put while steps change under it,
    /// so a double click would skip two.
    func pressSkip(isRepeat: Bool) {
        guard isSettled(isRepeat: isRepeat) else { return }
        advance()
    }

    /// False for a key repeat, or for a press within `stepSettleInterval`
    /// of the step appearing.
    private func isSettled(isRepeat: Bool) -> Bool {
        !isRepeat && now().timeIntervalSince(stepShownAt) >= Self.stepSettleInterval
    }

    func requestMicrophone() {
        Permissions.requestMicrophone { [weak self] granted in
            self?.microphoneGranted = granted
            self?.microphoneDenied = !granted
        }
    }

    func requestInputMonitoring() {
        // Prompt (registers Velora in the list) then open the pane so the user
        // can flip the switch even if the prompt was previously dismissed.
        Permissions.requestInputMonitoring()
        Permissions.openInputMonitoringSettings()
    }

    func requestAccessibility() {
        Permissions.promptAccessibility()
        Permissions.openAccessibilitySettings()
    }

    /// Applies the setup step's answers: Smart Writing first, then the
    /// language scope, whose speech-model callback is what launches the
    /// engine on a first run — so both land in config.json before it reads
    /// them. When the recommended speech model for the scope differs from
    /// the one already selected, switches to it. Runs before the user can
    /// touch the model picker, so the switch is the first-run default
    /// adoption; a permission repair re-run preserves an unchanged custom
    /// model choice.
    func commitLanguageChoice() {
        guard !languageChoiceCommitted,
              ["english", "multilingual"].contains(languageScope) else { return }
        languageChoiceCommitted = true
        let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        commitSmartWriting(ramGB: ramGB)
        // Portable settings copied to a new Mac are deliberate choices too,
        // even though that Mac has never completed onboarding.
        if (appConfig.onboardingComplete || appConfig.preservesSetupModelChoice)
            && appConfig.languageScope == languageScope {
            if !appConfig.onboardingComplete { onSpeechModelChosen?(appConfig.sttModel) }
            return
        }
        appConfig.languageScope = languageScope
        let recommended = STTModel.recommended(languageScope: languageScope, ramGB: ramGB)
        if let onSpeechModelChosen {
            onSpeechModelChosen(recommended)
        } else if !appConfig.onboardingComplete {
            // A first-run config is committed before the engine launches.
            appConfig.sttModel = recommended
        } else {
            downloads.select(model: recommended, kind: .stt)
        }
    }

    /// Off only clears `cleanup_enabled`, keeping the model for a later
    /// change of mind. Fast and Max Accuracy also pick the writing model:
    /// a running engine switches with `set_model`; before launch the
    /// choice is written where the engine reads it at startup.
    private func commitSmartWriting(ramGB: Double) {
        appConfig.cleanupEnabled = smartWriting != .off
        let preserved = appConfig.onboardingComplete || appConfig.preservesSetupModelChoice
        guard !preserved || smartWriting != initialSmartWriting,
              let model = smartWriting.cleanupModelID(ramGB: ramGB) else { return }
        if downloads.isCurrent {
            downloads.select(model: model, kind: .cleanup)
        } else {
            appConfig.cleanupModel = model
        }
    }
}

/// Fixed vertical rhythm shared by every onboarding step: title pinned
/// 32 pt from the top, content centered in the remaining space, primary
/// button pinned 32 pt above the page dots, 24 pt side margins.
private enum OnboardingLayout {
    static let titleTop: CGFloat = 32
    static let buttonBottom: CGFloat = 32
    static let sideMargin: CGFloat = 24
    /// Side of the app icon on the welcome step.
    static let welcomeIconSide: CGFloat = 72
    /// Width of the welcome and setup content column.
    static let contentWidth: CGFloat = 500
}

/// Seven-step onboarding flow (design brief §4.2): welcome → setup →
/// microphone → input monitoring → accessibility → hotkey → try it.
/// 640×520, dot page indicator, push transitions, Skip on every step after
/// welcome. Welcome states the privacy promise in full; setup asks the two
/// model questions: languages (multilingual or English-only Qwen3-ASR) and
/// Smart Writing (LFM3 Fast, Qwen 4B Max Accuracy, or off).
struct OnboardingView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch model.step {
                case .welcome: welcomeStep.transition(.push(from: .trailing))
                case .setup: setupStep.transition(.push(from: .trailing))
                case .microphone: microphoneStep.transition(.push(from: .trailing))
                case .inputMonitoring: inputMonitoringStep.transition(.push(from: .trailing))
                case .accessibility: accessibilityStep.transition(.push(from: .trailing))
                case .hotkey: hotkeyStep.transition(.push(from: .trailing))
                case .tryIt: tryItStep.transition(.push(from: .trailing))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footer
        }
        .frame(width: 640, height: 520)
        // Same canvas and corner glow as the main window (WindowShell).
        .background(WindowGlow().ignoresSafeArea())
        .background(VeloraPanel.canvas.ignoresSafeArea())
    }

    /// True when the press is an autorepeat of a held key: a held Return
    /// must not walk through the steps. `isARepeat` is only valid on key
    /// events, so a click reads false.
    private static var pressIsRepeat: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    // MARK: - Step scaffold

    /// Shared vertical structure: fixed title, centered content block,
    /// pinned primary button (see `OnboardingLayout`).
    private func stepLayout(
        title: String,
        contentSpacing: CGFloat = VeloraSpacing.xl,
        @ViewBuilder content: () -> some View,
        @ViewBuilder button: () -> some View
    ) -> some View {
        VStack(spacing: 0) {
            // The shell's serif title voice; SerifHeadline adds the full stop.
            SerifHeadline(title)
                .multilineTextAlignment(.center)
                .padding(.top, OnboardingLayout.titleTop)

            VStack(spacing: contentSpacing) {
                content()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            button()
                .padding(.bottom, OnboardingLayout.buttonBottom)
        }
        .padding(.horizontal, OnboardingLayout.sideMargin)
    }

    // MARK: - Steps

    /// The privacy promise is required copy, so it sits on the first screen
    /// in full, not behind an extra click. Network exceptions stay next to
    /// the claim: a promise with a hidden asterisk is worse than no promise.
    private var welcomeStep: some View {
        stepLayout(title: L10n.text("You talk. Velora types"), contentSpacing: VeloraSpacing.l) {
            // The real app icon, as in About and the update window.
            Image(nsImage: VeloraAppInfo.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: OnboardingLayout.welcomeIconSide, height: OnboardingLayout.welcomeIconSide)
                .accessibilityHidden(true)
            Text(L10n.text("Hold a key, talk, let go. The words appear wherever your cursor is: an email, Slack, a terminal."))
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 440)
            HStack(alignment: .top, spacing: VeloraSpacing.m) {
                Image(systemName: "airplane")
                    .font(.system(size: 20))
                    .foregroundStyle(VeloraBrand.iconGradient)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                    Text(L10n.text("Your voice stays on this Mac"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(L10n.text("Velora has no dictation server. Your audio, the screenshots it takes and the text it reads on screen stay on this Mac and are never sent to us. Nothing it reads on screen is kept."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Text(L10n.text("Dictation works with no internet. Velora goes online only for setup, model downloads, update checks, and syncing your Dictionary through iCloud."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(VeloraSpacing.l)
            .frame(width: OnboardingLayout.contentWidth)
            .background(
                VeloraPanel.groupFill,
                in: RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
            .accessibilityElement(children: .combine)
        } button: {
            Button(L10n.text("Get Started")) { model.pressContinue(isRepeat: Self.pressIsRepeat) }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut(.defaultAction)
        }
    }

    /// The two questions that decide what downloads next, on one screen.
    /// Languages is a two-way segmented answer; Smart Writing gets radio
    /// cards because each answer trades download size and speed against
    /// accuracy, and that consequence deserves more than a dropdown.
    private var setupStep: some View {
        stepLayout(title: L10n.text("Set up dictation"), contentSpacing: VeloraSpacing.l) {
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                setupSectionLabel(L10n.text("Languages"))
                Picker(L10n.text("Languages you dictate"), selection: $model.languageScope) {
                    Text(L10n.text("Auto · Multilingual")).tag("multilingual")
                    Text(L10n.text("English Only")).tag("english")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: OnboardingLayout.contentWidth)
                Text(L10n.text(model.languageScope == "english"
                     ? "Fastest. Uses Cohere Transcribe 2 Nano (~35 ms, 340 MB)."
                     : "Recommended. Mix English, Spanish, Hindi, and 27 more languages in one dictation."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                setupSectionLabel(L10n.text("Smart Writing"))
                ForEach(SmartWritingChoice.allCases) { choice in
                    SetupChoiceCard(
                        title: Self.smartWritingTitle(choice),
                        badge: choice == .fast ? L10n.text("Recommended") : nil,
                        meta: Self.smartWritingMeta(choice),
                        detail: Self.smartWritingDetail(choice),
                        selected: model.smartWriting == choice) {
                            model.smartWriting = choice
                        }
                }
            }
        } button: {
            Button(L10n.text("Continue")) { model.pressContinue(isRepeat: Self.pressIsRepeat) }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func setupSectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    static func smartWritingTitle(_ choice: SmartWritingChoice) -> String {
        switch choice {
        case .fast: return L10n.text("LFM3 Fast")
        case .maxAccuracy: return L10n.text("Qwen 4B Max Accuracy")
        case .off: return L10n.text("Off (Speech Only)")
        }
    }

    /// Download size for this Mac, then speed. Max Accuracy names the
    /// variant this Mac's memory gets rather than a range.
    static func smartWritingMeta(
        _ choice: SmartWritingChoice,
        ramGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    ) -> String {
        switch choice {
        case .fast:
            let size = CleanupModel.catalog(CleanupModel.recommendedFastID)?.size ?? ""
            return L10n.format("%@ · ~60 ms", size)
        case .maxAccuracy:
            let size = CleanupModel.catalog(CleanupModel.recommendedMaxAccuracyID(ramGB: ramGB))?.size ?? ""
            return L10n.format("%@ · ~3× slower", size)
        case .off:
            return L10n.text("0 GB extra")
        }
    }

    static func smartWritingDetail(_ choice: SmartWritingChoice) -> String {
        switch choice {
        case .fast: return L10n.text("Covers 90% of dictation, live cleanup, and Action Mode.")
        case .maxAccuracy: return L10n.text("Stronger on heavy prose edits and dense meetings. Uses more memory.")
        case .off: return L10n.text("Instant raw transcription with no rewriting model.")
        }
    }

    /// The permission card plus a real check: which device dictation will use
    /// and why, a device picker, and a level meter that opens the microphone
    /// only while the user is testing it. A permission prompt alone leaves the
    /// user guessing whether their input actually reaches the app.
    private var microphoneStep: some View {
        permissionStep(
            title: L10n.text("Allow the microphone"),
            card: PermissionCard(
                symbol: "mic.fill",
                title: L10n.text("Microphone"),
                explanation: L10n.text("Velora turns your voice into text on this Mac. The audio goes nowhere else."),
                granted: model.microphoneGranted,
                buttonTitle: model.microphoneDenied ? L10n.text("Open Settings") : L10n.text("Allow Access"),
                action: {
                    if model.microphoneDenied {
                        Permissions.openMicrophoneSettings()
                    } else {
                        model.requestMicrophone()
                    }
                }),
            continueEnabled: model.canContinue(from: .microphone),
            extra: { OnboardingMicCheckCard(granted: model.microphoneGranted) })
    }

    private var inputMonitoringStep: some View {
        permissionStep(
            title: L10n.text("Allow Input Monitoring"),
            card: PermissionCard(
                symbol: "keyboard.fill",
                title: L10n.text("Input Monitoring"),
                explanation: L10n.text("Lets Velora notice your dictation key in every app. Without it, the key does nothing."),
                granted: model.inputMonitoringGranted,
                buttonTitle: L10n.text("Open Settings"),
                action: { model.requestInputMonitoring() }),
            continueEnabled: model.canContinue(from: .inputMonitoring),
            staleHint: !model.inputMonitoringGranted)
            // Fire the native "Velora would like to monitor input" prompt as
            // soon as the step appears — this also registers Velora in the
            // Input Monitoring list so the toggle exists when the pane opens.
            .onAppear {
                if !model.inputMonitoringGranted { Permissions.requestInputMonitoring() }
            }
    }

    private var accessibilityStep: some View {
        permissionStep(
            title: L10n.text("Allow Accessibility"),
            card: PermissionCard(
                symbol: "accessibility",
                title: L10n.text("Accessibility"),
                explanation: L10n.text("Lets Velora type the finished text into the app you're in. Without it, Velora hears you but can't type."),
                granted: model.accessibilityGranted,
                buttonTitle: L10n.text("Open Settings"),
                action: { model.requestAccessibility() }),
            continueEnabled: model.canContinue(from: .accessibility),
            staleHint: !model.accessibilityGranted)
    }

    private func permissionStep(
        title: String, card: PermissionCard, continueEnabled: Bool,
        staleHint: Bool = false
    ) -> some View {
        permissionStep(
            title: title, card: card, continueEnabled: continueEnabled,
            staleHint: staleHint, extra: { EmptyView() })
    }

    /// The same step with one more block under the card (the microphone step's
    /// device check). A separate overload rather than a defaulted generic: a
    /// default `EmptyView` closure cannot be inferred for the other steps.
    private func permissionStep<Extra: View>(
        title: String, card: PermissionCard, continueEnabled: Bool,
        staleHint: Bool = false,
        @ViewBuilder extra: () -> Extra
    ) -> some View {
        stepLayout(title: title) {
            card
            // TCC grants are tied to the app's code signature. After an app
            // update whose signature changed, an old "Velora" row can linger
            // in the list, toggled on, while the running build stays denied —
            // toggling it does nothing. Removing and re-adding fixes it. Shown
            // only while the permission reads as not granted.
            if staleHint {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                    Text(L10n.text("Velora already in the list but the switch won't stick? Select it, click “−”, then add Velora back. An older Velora build was signed differently, so macOS needs the entry re-added."))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 480, alignment: .leading)
                .padding(.top, VeloraSpacing.xs)
            }
            extra()
        } button: {
            Button(L10n.text("Continue")) { model.pressContinue(isRepeat: Self.pressIsRepeat) }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut(.defaultAction)
                .disabled(!continueEnabled)
        }
    }

    private var hotkeyStep: some View {
        stepLayout(title: L10n.text("Pick your dictation key")) {
            Text(L10n.text("Hold it, talk, let go, and the text appears. Or tap once to start and tap again to stop."))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 440)

            // The recorder is keycap-styled; click it to capture any combo
            // or a bare modifier, or use a quick pick below.
            HotkeyRecorderView(hotkey: $model.hotkey)
                .fixedSize(horizontal: true, vertical: false)
        } button: {
            Button(L10n.text("Continue")) { model.pressContinue(isRepeat: Self.pressIsRepeat) }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var tryItStep: some View {
        let setup = model.setupState
        return stepLayout(title: setup.canTryIt ? "Try it" : "Set up speech",
                          contentSpacing: VeloraSpacing.s) {
            if setup.canTryIt {
                Text(L10n.format("Click the box, hold %@, and say anything.", model.hotkey.displayLabel))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                TryItEditor(text: $model.tryItText)
                    .frame(width: 480, height: model.downloads.downloads.contains { $0.kind == .cleanup && $0.state != .ready } ? 90 : 160)

                if model.downloads.downloads.contains(where: { $0.kind == .cleanup && $0.state != .ready }) {
                    ScrollView {
                        DownloadRecoveryView(state: model.downloads, kind: .cleanup)
                    }
                    .frame(width: 480, height: 150)
                }

                // Fixed-height slot so the success label never shifts the layout.
                Group {
                    if model.dictationSucceeded {
                        // Green text measured 1.9:1 on light: only the glyph
                        // is green, the words stay primary.
                        Label {
                            Text(L10n.text("You're set up."))
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(VeloraStatus.success)
                        }
                        .font(.callout.weight(.medium))
                        .transition(.opacity)
                    }
                }
                .frame(height: VeloraSpacing.xl)
            } else {
                VStack(spacing: VeloraSpacing.m) {
                    if model.downloads.downloads.isEmpty, let status = setup.status {
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        DownloadRecoveryView(state: model.downloads)
                    }
                    .frame(maxHeight: 220)
                    Text(L10n.text("You can close setup. Recovery stays in Settings › Models."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(VeloraSpacing.l)
                .frame(width: 480)
                .background(VeloraPanel.groupFill,
                            in: RoundedRectangle(cornerRadius: VeloraRadius.card))
            }
        } button: {
            // No Return here: in the try-it box Return is a newline, and
            // Continue in the Background closes setup mid-download, so it
            // takes a deliberate click, past the settle gate: it sits where
            // the hotkey step's Continue was.
            Button(setup.primaryActionTitle) { model.pressContinue(isRepeat: Self.pressIsRepeat) }
                .buttonStyle(.primaryCapsule)
                .disabled(setup.canTryIt && !model.dictationSucceeded)
        }
        .animation(VeloraMotion.standard, value: setup.canTryIt)
    }

    // MARK: - Footer (dots + skip)

    private var footer: some View {
        ZStack {
            // 6 pt dot page indicator
            HStack(spacing: VeloraSpacing.s) {
                ForEach(OnboardingModel.Step.allCases, id: \.rawValue) { step in
                    Circle()
                        .fill(step == model.step ? VeloraBrand.sky.color : Color.secondary.opacity(0.3))
                        .frame(width: 6, height: 6)
                }
            }
            HStack {
                Spacer()
                if model.step != .welcome {
                    Button(L10n.text("Skip")) { model.pressSkip(isRepeat: Self.pressIsRepeat) }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, OnboardingLayout.sideMargin)
        }
        .frame(height: 44)
        .padding(.bottom, VeloraSpacing.s)
    }
}

// MARK: - Setup choice card (onboarding)

/// One selectable answer on the setup step: a compact card with a radio
/// selection state, not a toggle — the answers to one question are not
/// independent switches. Callers pass localized text.
private struct SetupChoiceCard: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let title: String
    let badge: String?
    let meta: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(selected ? VeloraStatus.success : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(VeloraBrand.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(VeloraBrand.accent.opacity(0.14)))
                        }
                        Spacer(minLength: VeloraSpacing.s)
                        Text(meta)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, VeloraSpacing.l)
            .padding(.vertical, 10)
            .frame(width: OnboardingLayout.contentWidth)
            .background(
                VeloraPanel.groupFill,
                in: RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous)
                    .strokeBorder(
                        selected ? VeloraBrand.sky.color.opacity(0.6) : Color.clear,
                        lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([badge, meta, detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .animation(reduceMotion ? nil : VeloraMotion.quick, value: selected)
    }
}

// MARK: - Permission card (design brief §4.2)

struct PermissionCard: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let symbol: String
    let title: String
    let explanation: String
    let granted: Bool
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: VeloraSpacing.m) {
            ZStack {
                Circle()
                    .fill(VeloraBrand.sky.color.opacity(granted ? 0.0 : 0.15))
                    .frame(width: 44, height: 44)
                if granted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(VeloraStatus.success)
                        .symbolEffect(.bounce, value: granted)
                        .transition(.opacity)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 22))
                        .foregroundStyle(VeloraBrand.sky.color)
                }
            }
            .animation(VeloraMotion.quick, value: granted)

            VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                Text(L10n.text(title))
                    .font(.system(size: 15, weight: .semibold))
                Text(L10n.text(explanation))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            // Granted is a state, not an action: a label in place of a dead
            // button. The green check in the leading circle is the card's
            // one status glyph; green text measured 1.83:1 on the card fill,
            // so the word stays secondary.
            if granted {
                Text(L10n.text("Granted"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Button(L10n.text(buttonTitle), action: action)
            }
        }
        .padding(VeloraSpacing.l)
        .frame(width: 480)
        // The one card style (GroupCard): grouped-Form fill, no border.
        .background(
            VeloraPanel.groupFill,
            in: RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous))
    }
}

// MARK: - Try-it editor

private struct TryItEditor: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(VeloraSpacing.s)
            .background(VeloraPanel.card, in: RoundedRectangle(cornerRadius: VeloraRadius.tile))
            .overlay(
                RoundedRectangle(cornerRadius: VeloraRadius.tile)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.8), lineWidth: 1))
    }
}
