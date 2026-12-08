import AppKit
import SwiftUI

// MARK: - Policy

/// What the one-time "Faster local models are ready" announcement offers
/// this Mac. Nil from the policy means: stay quiet.
struct ModelUpgradeOffer: Equatable {
    struct SpeechOption: Equatable, Identifiable {
        let id: String
        let name: String
        let detail: String
    }

    /// Cohere Nano and the Qwen3-ASR tier for this Mac's memory; empty when
    /// the current speech model is already current-generation.
    let speechOptions: [SpeechOption]
    /// The option preselected for the user's language scope.
    let recommendedSpeech: String?
    /// The speech model serving now, offered as "Keep" when both cards show.
    let currentSpeech: String
    /// LFM3 Fast replaces an older Smart Writing model.
    let offersWriting: Bool

    var offersSpeech: Bool { !speechOptions.isEmpty }
}

/// When the announcement may appear. Pure: every input is passed in, so the
/// gate is testable without a window, an engine, or real defaults.
///
///     first-run onboarding / not yet onboarded ─▶ never
///     already answered this milestone ─────────▶ never
///     speech already Qwen3-ASR or Cohere Nano
///       and writing already LFM3 (or off) ──────▶ never
///     otherwise ───────────────────────────────▶ offer the cards that apply
enum ModelUpgradePromptPolicy {
    /// Bump to announce a later generation; an answer covers one milestone.
    static let milestone = "2026-12-cohere-nano-lfm3"

    static func offer(
        onboardedBeforeLaunch: Bool,
        seenMilestone: String?,
        sttModel: String,
        cleanupEnabled: Bool,
        cleanupModel: String?,
        legacyNativeCleanup: Bool,
        languageScope: String,
        ramGB: Double
    ) -> ModelUpgradeOffer? {
        guard onboardedBeforeLaunch, seenMilestone != milestone else { return nil }
        let speechUpgrade = speechUpgradeApplies(sttModel)
        let writingUpgrade = writingUpgradeApplies(
            cleanupEnabled: cleanupEnabled, cleanupModel: cleanupModel,
            legacyNativeCleanup: legacyNativeCleanup)
        guard speechUpgrade || writingUpgrade else { return nil }

        var options: [ModelUpgradeOffer.SpeechOption] = []
        var recommended: String?
        if speechUpgrade {
            let qwen = ramGB >= 16
                ? "mlx-community/Qwen3-ASR-1.7B-4bit" : "mlx-community/Qwen3-ASR-0.6B-8bit"
            options = [
                .init(id: STTModel.cohereNanoID, name: "Cohere Transcribe 2 Nano",
                      detail: "Up to 7× faster for English & Spanish, 2.5% WER"),
                .init(id: qwen, name: ramGB >= 16 ? "Qwen3-ASR" : "Qwen3-ASR Fast",
                      detail: "39% faster than Whisper Turbo, 30 languages incl. Hindi & Hinglish"),
            ]
            recommended = languageScope == "english" ? STTModel.cohereNanoID : qwen
        }
        return ModelUpgradeOffer(
            speechOptions: options, recommendedSpeech: recommended,
            currentSpeech: sttModel, offersWriting: writingUpgrade)
    }

    /// Whisper, Parakeet, Bark and the like. A custom local weights file is
    /// a deliberate choice, never an upgrade target.
    static func speechUpgradeApplies(_ sttModel: String) -> Bool {
        guard !sttModel.isEmpty, !sttModel.hasPrefix("/"), !sttModel.hasPrefix("~") else {
            return false
        }
        return !STTModel.isCurrentGeneration(sttModel)
    }

    /// Smart Writing on, running something other than LFM3 Fast. An unset
    /// model is the LFM3 default; the old trial switch also runs LFM3.
    static func writingUpgradeApplies(
        cleanupEnabled: Bool, cleanupModel: String?, legacyNativeCleanup: Bool
    ) -> Bool {
        guard cleanupEnabled, !legacyNativeCleanup,
              let model = cleanupModel, !model.isEmpty else { return false }
        return model != CleanupModel.recommendedFastID
    }
}

// MARK: - Model

final class ModelUpgradePromptModel: ObservableObject {
    /// The "keep what I have" speech answer.
    static let keepSpeech = "keep-current-speech"

    let offer: ModelUpgradeOffer
    @Published var speechChoice: String
    @Published var switchWriting: Bool
    /// Selection needs a live engine snapshot; the primary button waits on it.
    @Published var engineReady: Bool

    var onSwitch: ((_ speech: String?, _ writing: String?) -> Void)?
    var onKeep: (() -> Void)?

    init(offer: ModelUpgradeOffer, engineReady: Bool = true) {
        self.offer = offer
        speechChoice = offer.recommendedSpeech ?? Self.keepSpeech
        switchWriting = offer.offersWriting
        self.engineReady = engineReady
    }

    /// Both cards show, so "keep my speech model" is a real third answer.
    var offersKeepSpeech: Bool { offer.offersSpeech && offer.offersWriting }

    /// What Switch & Download would request, nil per kind for "no change".
    var plannedSpeech: String? {
        guard offer.offersSpeech, speechChoice != Self.keepSpeech else { return nil }
        return speechChoice
    }

    var plannedWriting: String? {
        offer.offersWriting && switchWriting ? CleanupModel.recommendedFastID : nil
    }

    var hasChange: Bool { plannedSpeech != nil || plannedWriting != nil }

    func confirm() { onSwitch?(plannedSpeech, plannedWriting) }
    func keep() { onKeep?() }
}

// MARK: - View

/// A quiet, one-screen announcement: what got faster, the one or two
/// choices that matter on this Mac, and two ways out.
struct ModelUpgradePromptView: View {
    @ObservedObject var model: ModelUpgradePromptModel

    static let width: CGFloat = 560

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.l) {
            header
            if model.offer.offersSpeech { speechCard }
            if model.offer.offersWriting { writingCard }
            footer
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .padding(.bottom, VeloraSpacing.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(VeloraPanel.canvas)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: VeloraSpacing.m + 2) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(VeloraBrand.iconGradient)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("Faster local models are ready"))
                    .font(.system(size: 20, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(L10n.text("This update brings smaller models that transcribe and write several times faster on this Mac, still fully on-device."))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var speechCard: some View {
        card(title: L10n.text("Speech")) {
            ForEach(Array(model.offer.speechOptions.enumerated()), id: \.element.id) { index, option in
                if index > 0 { divider }
                optionRow(
                    title: L10n.text(option.name),
                    detail: L10n.text(option.detail),
                    badge: option.id == model.offer.recommendedSpeech ? L10n.text("Recommended") : nil,
                    selected: model.speechChoice == option.id,
                    radio: true
                ) { model.speechChoice = option.id }
            }
            if model.offersKeepSpeech {
                divider
                optionRow(
                    title: L10n.text("Keep current speech model"),
                    detail: currentSpeechName,
                    badge: nil,
                    selected: model.speechChoice == ModelUpgradePromptModel.keepSpeech,
                    radio: true
                ) { model.speechChoice = ModelUpgradePromptModel.keepSpeech }
            }
        }
    }

    private var writingCard: some View {
        card(title: L10n.text("Smart Writing")) {
            optionRow(
                title: L10n.text("LFM3 Fast"),
                detail: L10n.text("4–6× faster, 1/3 the memory. Covers 90% of dictation, Action Mode, and meetings."),
                badge: L10n.text("Recommended"),
                selected: model.switchWriting,
                radio: false
            ) { model.switchWriting.toggle() }
        }
    }

    private var footer: some View {
        HStack(spacing: VeloraSpacing.s) {
            Text(model.engineReady
                 ? L10n.text("Downloads run in the background. Your current models keep working until the new ones are ready.")
                 : L10n.text("Waiting for the model engine…"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: VeloraSpacing.m)
            Button(L10n.text("Keep Current")) { model.keep() }
                .buttonStyle(.capsule)
                .keyboardShortcut(.cancelAction)
            Button(L10n.text("Switch & Download")) { model.confirm() }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.engineReady || !model.hasChange)
        }
        .padding(.top, VeloraSpacing.xs)
    }

    private var currentSpeechName: String {
        let id = model.offer.currentSpeech
        return STTModel.all.first { $0.id == id }?.displayName
            ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    private var divider: some View {
        Rectangle().fill(VeloraPanel.hairline).frame(height: 1).padding(.leading, 42)
    }

    private func card<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content() }
                .background(
                    RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous)
                        .fill(VeloraPanel.card))
                .overlay(
                    RoundedRectangle(cornerRadius: VeloraRadius.card, style: .continuous)
                        .strokeBorder(VeloraPanel.hairline, lineWidth: 1))
        }
    }

    private func optionRow(
        title: String, detail: String, badge: String?, selected: Bool, radio: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: VeloraSpacing.m) {
                Image(systemName: radio
                      ? (selected ? "checkmark.circle.fill" : "circle")
                      : (selected ? "checkmark.square.fill" : "square"))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(VeloraBrand.accent) : AnyShapeStyle(.tertiary))
                    .frame(width: 18)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(VeloraBrand.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(VeloraBrand.accent.opacity(0.14)))
                                .fixedSize()
                        }
                    }
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Window

/// Hosts the announcement in the app's shell chrome. Closing the window
/// with the traffic light answers nothing; it may return next launch.
final class ModelUpgradePromptWindowController: NSWindowController, NSWindowDelegate {
    private let model: ModelUpgradePromptModel
    private var holdsActivation = false
    var onClose: (() -> Void)?

    init(model: ModelUpgradePromptModel) {
        self.model = model
        let hosting = NSHostingController(rootView: ModelUpgradePromptView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        MainWindowController.applyShellChrome(to: window, title: "New Models")
        window.styleMask.remove(.resizable)
        window.styleMask.remove(.miniaturizable)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func present() {
        MainWindowController.presentShell(self, holding: &holdsActivation)
    }

    func windowWillClose(_ notification: Notification) {
        if holdsActivation {
            holdsActivation = false
            AppActivation.releaseRegular(for: window)
        }
        onClose?()
    }
}
