import AppKit
import Foundation
import SwiftUI

/// HUD capsule states. One surface morphs between them;
/// `hidden` carries an exit style because success and cancel dismiss with
/// different animations ("success bounces, cancellation doesn't").
enum HUDState: Equatable {
    enum ExitStyle: Equatable {
        /// hold 600 ms, easeOut 0.25s, opacity→0, scale→0.85
        case success
        /// easeOut 0.18s, opacity→0, scale→0.9, +8 pt down — no bounce
        case cancel
    }

    enum ActionResultStatus: Equatable {
        case verified
        case unverified
    }

    case hidden(ExitStyle)
    /// Persistent idle pill: a small always-on-screen capsule shown between
    /// sessions when "keep HUD on screen" is enabled. Click starts dictation;
    /// right-click opens quick actions.
    case standby
    case listening
    case transcribing
    /// Consent for an automatically detected call. It lives on the same
    /// non-activating panel as dictation so fullscreen meetings cannot hide it.
    case meetingSuggestion(title: String, source: String)
    /// Persistent meeting indicator. It stays visible for the full capture and
    /// includes the truth of whether the remote/system track is healthy.
    case meeting(title: String, systemAudio: Bool)
    /// A title-only end inference is uncertain, so the persistent meeting HUD
    /// asks instead of opening a separate modal or stopping silently.
    /// `silent`: a manual recording heard nothing on either track for
    /// minutes; the same question, raised by silence instead of the call.
    case meetingEnd(title: String, silent: Bool = false)
    /// A post-capture failure with direct recovery. Unlike a generic notice,
    /// this capsule must not turn a click into a new dictation.
    case meetingFailure(meetingID: String, message: String)
    case inserted
    case error(String)
    /// Learned-a-correction toast (Wispr-style): the misheard word struck
    /// through, the user's fix next to it. Shown briefly after Velora catches
    /// an edit to just-inserted text; auto-hidden by the controller.
    case learned(wrong: String, right: String)
    /// General transient toast: an SF Symbol + one line of text (file
    /// transcription done, etc.). Auto-hidden by whoever shows it.
    case notice(symbol: String, message: String)
    /// Proofread outcome: a status line over the changed words, deletions
    /// struck through in red and insertions in green. `segments` is the
    /// display excerpt (`TextDiff.excerpt`). Auto-hidden by the controller.
    case diff(symbol: String, message: String, segments: [TextDiff.Segment])
    /// Action completion stays in the non-activating HUD. Opening the target
    /// is a separate, explicit user click; unverified work never looks done.
    case actionResult(
        id: String,
        status: ActionResultStatus,
        symbol: String,
        message: String,
        appName: String?)
    /// An action is about to send, delete or pay, and waits. The hotkey
    /// monitor takes Return and Esc while this shows.
    case actionConfirm(title: String, detail: String)
    /// "Always use <Mode> in <App>?" after the same override twice. Answered
    /// by its two buttons.
    case ruleOffer(mode: String, appName: String, bundleID: String)

    var isHidden: Bool {
        if case .hidden = self { return true }
        return false
    }

    /// True when the HUD is not busy with a session — free for toasts and file
    /// transcription notices. The standby pill counts as available: it is
    /// idle chrome, not an active session.
    var isAvailable: Bool {
        isHidden || self == .standby
    }

    /// These capsules contain SwiftUI buttons. The hosting view must not
    /// intercept their clicks as whole-HUD dictation taps.
    var usesNativeMouseControls: Bool {
        switch self {
        case .error, .meetingSuggestion, .meeting, .meetingEnd, .meetingFailure,
             .actionResult, .actionConfirm, .ruleOffer:
            return true
        default: return false
        }
    }
}

/// Which panel edge the capsule hugs, derived from `HUDPosition`. Corner
/// presets anchor the capsule so it grows inward from the screen edge instead
/// of expanding symmetrically off-screen. Raw values persist the anchor for
/// dragged (custom) positions.
enum HUDEdge: String, Codable {
    case leading, center, trailing

    /// `custom` positions carry their own stored anchor (chosen from where the
    /// pill was dropped — see `HUDPanel.customAnchor`) so a pill parked near a
    /// screen edge grows toward open space instead of cropping off-screen.
    static func edge(for position: HUDPosition, custom: HUDEdge = .center) -> HUDEdge {
        switch position {
        case .bottomLeft, .topLeft: return .leading
        case .bottomRight, .topRight: return .trailing
        case .bottomCenter, .topCenter: return .center
        case .custom: return custom
        }
    }
}

/// The context chip shown at the pill's leading edge: the frontmost app's
/// actual icon, the mode that app will get, and in a browser the website that
/// chose it. While the chip is `switchable` it is a button that opens the mode
/// strip.
struct HUDSessionContext: Equatable {
    let appIcon: NSImage?
    /// The app's bundle id: what a change of app is told apart by.
    let appID: String?
    let modeName: String
    /// The website a rule matched ("claude.ai"), shown under the mode name.
    let siteName: String?
    let livePreview: Bool
    let autoSend: Bool
    let autoSendGuarded: Bool
    let sendShortcutLabel: String?
    let switchable: Bool

    init(
        appIcon: NSImage?,
        appID: String? = nil,
        modeName: String,
        siteName: String? = nil,
        livePreview: Bool = false,
        autoSend: Bool = false,
        autoSendGuarded: Bool = false,
        sendShortcutLabel: String? = nil,
        switchable: Bool = false
    ) {
        var normalized: NSImage?
        if let source = appIcon, let copy = source.copy() as? NSImage {
            copy.size = NSSize(
                width: HUDGeometry.chipIconSide,
                height: HUDGeometry.chipIconSide)
            normalized = copy
        }
        self.init(
            normalizedIcon: normalized, appID: appID, modeName: modeName, siteName: siteName,
            livePreview: livePreview, autoSend: autoSend, autoSendGuarded: autoSendGuarded,
            sendShortcutLabel: sendShortcutLabel, switchable: switchable)
    }

    /// For an icon that is already the chip's size, so a change of mode or a
    /// lock never copies the image again (the release path calls it).
    private init(
        normalizedIcon: NSImage?, appID: String?, modeName: String, siteName: String?,
        livePreview: Bool, autoSend: Bool, autoSendGuarded: Bool,
        sendShortcutLabel: String?, switchable: Bool
    ) {
        appIcon = normalizedIcon
        self.appID = appID
        self.modeName = modeName
        self.siteName = siteName
        self.livePreview = livePreview
        self.autoSend = autoSend
        self.autoSendGuarded = autoSendGuarded
        self.sendShortcutLabel = sendShortcutLabel
        self.switchable = switchable
    }

    /// The same session with another mode in the chip (a language suffix, a
    /// pick on the strip, an app switch). Everything else carries over.
    func with(
        modeName: String? = nil, siteName: String?? = nil, switchable: Bool? = nil
    ) -> HUDSessionContext {
        HUDSessionContext(
            normalizedIcon: appIcon, appID: appID,
            modeName: modeName ?? self.modeName,
            siteName: siteName ?? self.siteName,
            livePreview: livePreview, autoSend: autoSend,
            autoSendGuarded: autoSendGuarded, sendShortcutLabel: sendShortcutLabel,
            switchable: switchable ?? self.switchable)
    }

    static func == (lhs: HUDSessionContext, rhs: HUDSessionContext) -> Bool {
        lhs.appIcon === rhs.appIcon
            && lhs.appID == rhs.appID
            && lhs.modeName == rhs.modeName
            && lhs.siteName == rhs.siteName
            && lhs.livePreview == rhs.livePreview
            && lhs.autoSend == rhs.autoSend
            && lhs.autoSendGuarded == rhs.autoSendGuarded
            && lhs.sendShortcutLabel == rhs.sendShortcutLabel
            && lhs.switchable == rhs.switchable
    }
}

/// Which context reached the writing model for this dictation. Each badge on
/// the live card is lit only when it was captured AND the mode has it on;
/// after `final` the engine's `context_used` is the truth.
struct HUDContextBadges: Equatable {
    var app = false
    var selection = false
    var clipboard = false

    init(app: Bool = false, selection: Bool = false, clipboard: Bool = false) {
        self.app = app
        self.selection = selection
        self.clipboard = clipboard
    }

    /// What was captured at start, narrowed by what the mode asks for.
    init(captured: Set<String>, app modeApp: Bool, selection modeSelection: Bool,
         clipboard modeClipboard: Bool) {
        self.init(
            app: modeApp && captured.contains("app"),
            selection: modeSelection && captured.contains("selection"),
            clipboard: modeClipboard && captured.contains("clipboard"))
    }

    init(contextUsed: [String]) {
        self.init(
            app: contextUsed.contains("app"),
            selection: contextUsed.contains("selection"),
            clipboard: contextUsed.contains("clipboard"))
    }
}

/// The strip of modes beside the pill: pick one for this dictation, or retry
/// the last one in another.
struct HUDModeStrip: Equatable {
    struct Item: Equatable, Identifiable {
        let id: String
        let name: String
        let symbol: String
        /// 1...9, the digit that jumps here; nil past nine modes.
        let digit: Int?
    }

    enum Kind: Equatable {
        case choose
        case retry
    }

    var kind: Kind
    var items: [Item]
    var selectedID: String?

    init(kind: Kind, modes: [ModeChoice], selectedName: String?) {
        self.kind = kind
        items = modes.enumerated().map { index, mode in
            // Digits are keys of the recording strip only; Retry is clicked.
            Item(id: mode.id, name: mode.name, symbol: mode.symbol,
                 digit: kind == .choose && index < 9 ? index + 1 : nil)
        }
        selectedID = selectedName?.lowercased()
    }

    var title: String? { kind == .retry ? "Retry in…" : nil }
}

/// Observable state driving the HUD view. Main-actor only.
final class HUDModel: ObservableObject {
    @Published var state: HUDState = .hidden(.cancel)
    /// Horizontal anchor for the capsule inside the panel (set by HUDPanel
    /// from the position preference).
    @Published var edge: HUDEdge = .center
    /// Set when recording starts; drives the m:ss timer text.
    @Published var recordingStart: Date? {
        didSet { resetElapsedTimer() }
    }
    @Published private(set) var displayedElapsedSeconds = 0
    var timerTier: HUDGeometry.TimerTier { .init(seconds: displayedElapsedSeconds) }
    private var elapsedTimer: Timer?
    /// Context chip contents for the active session (nil until a session
    /// begins; the chip is simply absent then).
    @Published var sessionContext: HUDSessionContext?
    /// What the idle pill shows when the pointer is over it: the app in front
    /// and the mode it will get. Kept current by the controller.
    @Published var standbyContext: HUDSessionContext?
    /// True while the pointer is over the idle pill, which widens to show
    /// `standbyContext`. Driven by the panel's mouse tracking so the hit area
    /// grows with it.
    @Published var pointerOverStandby = false {
        didSet {
            if oldValue != pointerOverStandby { onPointerOverStandby?(pointerOverStandby) }
        }
    }
    var onPointerOverStandby: ((Bool) -> Void)?
    /// The take records with no key held (a tap or toggle mode), so there is
    /// nothing to release: the next press ends it.
    @Published var recordingLocked = false
    @Published var contextBadges = HUDContextBadges()
    @Published var strip: HUDModeStrip?
    /// Whether the strip sits above the pill; below it near the top of a screen.
    @Published var stripAbove = true
    /// Provisional text shown only for opaque Stream targets. It never enters
    /// the target field until the authoritative final is ready.
    @Published var liveTranscript = ""
    @Published var liveConfirmed = "" {
        didSet { syncLiveTranscript() }
    }
    @Published var liveTentative = "" {
        didSet { syncLiveTranscript() }
    }

    private func syncLiveTranscript() {
        liveTranscript = [liveConfirmed, liveTentative].filter { !$0.isEmpty }.joined(separator: " ")
    }
    @Published var routeStatus = ""
    /// Completed engine steps shown while the one dictation is finalizing.
    @Published var transcribeProgress = "Transcribing…"
    @Published var showsMultiStepProgress = false
    /// Optional hardware badge shown in the live HUD when recording on AirPods
    /// or Bluetooth Stereo HFP (e.g. "AirPods HD").
    @Published var activeInputBadge: String?
    /// Active auto-close countdown (seconds remaining) when a meeting end is
    /// detected, driving the draining bar and live label in `meetingEnd`.
    @Published var meetingEndCountdownRemaining: Int?
    @Published var meetingEndCountdownTotal: Int = 15
    /// Number of mid-recording Space-sent messages currently finalizing.
    @Published var inRecordingSendPendingCount: Int = 0
    /// Brief confirmation chip shown in the listening HUD after a mid-recording
    /// message is sent (auto-clears while recording continues).
    @Published var inRecordingSendFlash: String?
    private var inRecordingSendFlashWork: DispatchWorkItem?
    /// Waveform levels (not @Published — the Canvas polls it every frame via
    /// TimelineView; publishing per audio buffer would churn SwiftUI).
    let levels = WaveformLevelStore()

    /// The chip on the pill was clicked: open or close the mode strip.
    var onChipTap: (() -> Void)?
    /// A mode on the strip was chosen (`HUDModeStrip.Item.id`).
    var onStripPick: ((String) -> Void)?
    /// The pointer entered or left the strip, so it can stay open while read.
    var onStripHover: ((Bool) -> Void)?
    /// The answer to a held action step.
    var onActionConfirm: ((Bool) -> Void)?
    /// The rule offer's two answers.
    var onRuleOffer: ((Bool) -> Void)?
    /// Invoked by the error-state action button.
    var onRetry: (() -> Void)?
    /// Invoked by the stop control in the persistent meeting capsule.
    var onMeetingStop: (() -> Void)?
    var onMeetingSuggestionAccept: (() -> Void)?
    var onMeetingSuggestionDismiss: (() -> Void)?
    var onMeetingEndConfirm: (() -> Void)?
    var onMeetingEndKeep: (() -> Void)?
    var onMeetingEndDiscard: (() -> Void)?
    var onMeetingFailureOpen: ((String) -> Void)?
    var onMeetingFailureRetry: ((String) -> Void)?
    /// Invoked only when the user clicks an Action result with a target app.
    var onActionTargetOpen: ((String) -> Void)?
    /// Title of the error-state action button ("Retry" normally; "Open
    /// Settings" when the fix is granting a permission).
    @Published var retryTitle = "Retry"

    /// Resets per-session UI state as a new recording starts.
    func beginSession(context: HUDSessionContext?) {
        sessionContext = context
        liveConfirmed = ""
        liveTentative = ""
        liveTranscript = ""
        routeStatus = ""
        transcribeProgress = "Transcribing…"
        showsMultiStepProgress = false
        activeInputBadge = nil
        contextBadges = HUDContextBadges()
        inRecordingSendPendingCount = 0
        clearInRecordingSendFlash()
    }

    /// Clears provisional words when Space splits a message mid-recording while
    /// keeping the listening HUD alive for the next message.
    func resetLiveWordsForNextMessage(startedAt: Date) {
        liveConfirmed = ""
        liveTentative = ""
        liveTranscript = ""
        recordingStart = startedAt
    }

    func flashInRecordingSend(_ label: String, duration: TimeInterval = 1.1) {
        inRecordingSendFlashWork?.cancel()
        inRecordingSendFlash = label
        let work = DispatchWorkItem { [weak self] in
            self?.inRecordingSendFlash = nil
        }
        inRecordingSendFlashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func clearInRecordingSendFlash() {
        inRecordingSendFlashWork?.cancel()
        inRecordingSendFlashWork = nil
        inRecordingSendFlash = nil
    }

    private func resetElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        refreshElapsedSeconds()
        guard recordingStart != nil else { return }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshElapsedSeconds()
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private func refreshElapsedSeconds(at date: Date = Date()) {
        let elapsed = recordingStart.map {
            max(0, Int(date.timeIntervalSince($0)))
        } ?? 0
        if displayedElapsedSeconds != elapsed {
            displayedElapsedSeconds = elapsed
        }
    }

    deinit {
        elapsedTimer?.invalidate()
    }
}

/// Twelve-band spectrum state plus per-frame asymmetric smoothing, mirrored
/// center-out into 24 visible bars.
///
/// `push` happens on the main queue (audio level callback); `displayHeights`
/// is called from the Canvas draw closure each frame (also main). The lock
/// guards against any off-main access without imposing structure on callers.
final class WaveformLevelStore {
    static let barCount = 24
    static let halfCount = barCount / 2

    private let lock = NSLock()
    /// Index 0 = center bars (LOW frequency) … `halfCount - 1` = outer edge
    /// (HIGH frequency). A live frequency spectrum, so the bars respond to
    /// pitch (which bands light up) as well as loudness (how tall they get).
    private var targets = [Float](repeating: 0, count: WaveformLevelStore.halfCount)
    private var display = [CGFloat](repeating: 4, count: WaveformLevelStore.halfCount)
    private var latestLevel: Float = 0
    /// Rolling peak history + adaptive gain (modeled after Superwhisper's
    /// WaveFormNormalizer) so soft speech reads expressively and loud syllables
    /// never flatten into random clipping.
    private var recentPeaks: [Float] = []
    private static let peakHistorySize = 48
    private var adaptiveGain: Float = 1.4
    private var speechHoldCounter = 0
    private var lastFrameTime: TimeInterval?

    /// Dual-channel meeting levels (your mic vs. Mac/remote audio) for the
    /// live meeting pill's dual-channel waveform.
    static let meetingBarCount = 8
    private var meetingMicTarget: Float = 0
    private var meetingSystemTarget: Float = 0
    private var meetingMicEnvelope: CGFloat = 0
    private var meetingSystemEnvelope: CGFloat = 0
    private var meetingMicBars = [CGFloat](repeating: 3, count: WaveformLevelStore.meetingBarCount)
    private var meetingSystemBars = [CGFloat](repeating: 3, count: WaveformLevelStore.meetingBarCount)
    private var lastMeetingFrameTime: TimeInterval?

    /// Sets the target bar heights from a frequency spectrum: `bands[0]` (low)
    /// maps to the center bars, the highest band to the outer edges. Each value
    /// is a 0…1 magnitude. Bass in the middle reads as a natural, lively
    /// center-weighted waveform.
    func push(_ bands: [Float]) {
        guard !bands.isEmpty else { return }
        lock.lock()
        var peak: Float = 0
        for i in 0..<Self.halfCount {
            // Map halfCount bars onto the provided bands (nearest, tolerant of
            // a mismatched count).
            let idx = bands.count == Self.halfCount
                ? i
                : min(bands.count - 1, i * bands.count / Self.halfCount)
            let v = max(0, min(1, bands[idx]))
            targets[i] = v
            peak = max(peak, v)
        }
        latestLevel = peak
        if peak > 0.045 {
            recentPeaks.append(peak)
            if recentPeaks.count > Self.peakHistorySize {
                recentPeaks.removeFirst(recentPeaks.count - Self.peakHistorySize)
            }
            speechHoldCounter = 12
        } else if speechHoldCounter > 0 {
            speechHoldCounter -= 1
        }
        if !recentPeaks.isEmpty {
            let sorted = recentPeaks.sorted()
            let p88 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.88))]
            let desired = min(3.0, max(0.9, 0.82 / max(p88, 0.16)))
            adaptiveGain += (desired - adaptiveGain) * 0.14
        }
        lock.unlock()
    }

    /// Updates live meeting RMS levels (0…1) from the mic or system track.
    func pushMeetingLevel(mic: Float? = nil, system: Float? = nil) {
        lock.lock()
        if let mic {
            meetingMicTarget = max(0, min(1, mic))
        }
        if let system {
            meetingSystemTarget = max(0, min(1, system))
        }
        lock.unlock()
    }

    /// Clears all bars (called when a new recording starts).
    func reset() {
        lock.lock()
        targets = [Float](repeating: 0, count: Self.halfCount)
        display = [CGFloat](repeating: 4, count: Self.halfCount)
        latestLevel = 0
        recentPeaks.removeAll(keepingCapacity: true)
        adaptiveGain = 1.4
        speechHoldCounter = 0
        lastFrameTime = nil
        meetingMicTarget = 0
        meetingSystemTarget = 0
        meetingMicEnvelope = 0
        meetingSystemEnvelope = 0
        meetingMicBars = [CGFloat](repeating: 3, count: Self.meetingBarCount)
        meetingSystemBars = [CGFloat](repeating: 3, count: Self.meetingBarCount)
        lastMeetingFrameTime = nil
        lock.unlock()
    }

    /// Computes this frame's bar heights (center→edge, `halfCount` values),
    /// advancing frame-rate-independent smoothing state (smooth at 60Hz & 120Hz).
    func displayHeights(settle: Bool, time: TimeInterval) -> [CGFloat] {
        lock.lock()
        defer { lock.unlock() }

        let rawDt = lastFrameTime.map { time - $0 } ?? (1.0 / 60.0)
        lastFrameTime = time
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 20.0)

        let idle = latestLevel < 0.035 && speechHoldCounter == 0
        let maxH = HUDGeometry.waveformSize.height
        let attackK = CGFloat(1.0 - exp(-24.0 * dt))
        let decayRate = speechHoldCounter > 0 ? 7.5 : 11.5
        let decayK = CGFloat(1.0 - exp(-decayRate * dt))
        let gain = CGFloat(adaptiveGain)

        for i in 0..<Self.halfCount {
            let target: CGFloat
            if settle {
                target = 4
            } else if idle {
                let bell = cos(Double(i) / Double(Self.halfCount) * .pi * 0.48)
                let a = sin(time * 2 * .pi * 0.72 + Double(i) * 0.52)
                let b = sin(time * 2 * .pi * 0.34 - Double(i) * 0.28)
                target = 4.2 + CGFloat(bell * (1.8 * a + 0.9 * b + 1.4))
            } else {
                let normalized = min(1, CGFloat(targets[i]) * gain)
                // Gentle center-weighted bell envelope keeps outer high-freq
                // bands organic instead of spiky.
                let bell = CGFloat(0.68 + 0.32 * cos(Double(i) / Double(Self.halfCount) * .pi * 0.5))
                let shaped = pow(normalized, 0.78) * bell
                target = 4 + shaped * (maxH - 4)
            }
            let k = target > display[i] ? attackK : decayK
            display[i] += (target - display[i]) * k
        }
        return display
    }

    /// Computes dual-channel meeting waveform bars (`mic`, `system`) at native
    /// refresh rate for the persistent meeting pill.
    func displayMeetingBars(time: TimeInterval, maxHeight: CGFloat) -> (mic: [CGFloat], system: [CGFloat]) {
        lock.lock()
        defer { lock.unlock() }

        let rawDt = lastMeetingFrameTime.map { time - $0 } ?? (1.0 / 60.0)
        lastMeetingFrameTime = time
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 20.0)

        let attackK = CGFloat(1.0 - exp(-20.0 * dt))
        let decayK = CGFloat(1.0 - exp(-8.5 * dt))

        let micScaled = min(1, CGFloat(meetingMicTarget) * 2.4)
        let sysScaled = min(1, CGFloat(meetingSystemTarget) * 2.4)
        meetingMicEnvelope += (micScaled - meetingMicEnvelope) * (micScaled > meetingMicEnvelope ? attackK : decayK)
        meetingSystemEnvelope += (sysScaled - meetingSystemEnvelope) * (sysScaled > meetingSystemEnvelope ? attackK : decayK)

        let mid = Double(Self.meetingBarCount - 1) / 2.0
        for i in 0..<Self.meetingBarCount {
            let dist = abs(Double(i) - mid) / max(mid, 1)
            let bell = cos(dist * .pi * 0.45)
            let micWave = 0.58 + 0.25 * sin(time * 9.0 + Double(i) * 0.95) + 0.17 * cos(time * 13.5 - Double(i) * 1.3)
            let sysWave = 0.58 + 0.25 * sin(time * 8.2 + Double(i) * 1.1 + 1.4) + 0.17 * cos(time * 12.1 - Double(i) * 1.1)
            let micTarget = max(3, min(maxHeight, 3 + meetingMicEnvelope * CGFloat(bell * micWave) * (maxHeight - 3)))
            let sysTarget = max(3, min(maxHeight, 3 + meetingSystemEnvelope * CGFloat(bell * sysWave) * (maxHeight - 3)))
            meetingMicBars[i] += (micTarget - meetingMicBars[i]) * (micTarget > meetingMicBars[i] ? attackK : decayK)
            meetingSystemBars[i] += (sysTarget - meetingSystemBars[i]) * (sysTarget > meetingSystemBars[i] ? attackK : decayK)
        }
        return (meetingMicBars, meetingSystemBars)
    }
}
