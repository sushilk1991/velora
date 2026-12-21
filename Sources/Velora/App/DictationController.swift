import AppKit
import AVFoundation
import Foundation

/// Notification posted after text is successfully inserted (onboarding's
/// try-it step listens for this to gate "Finish").
extension Notification.Name {
    static let veloraDictationInserted = Notification.Name("VeloraDictationInserted")
}

/// Observes the dictation flow for UI (menubar icon states).
protocol DictationControllerDelegate: AnyObject {
    func dictationController(_ controller: DictationController, didChangePhase phase: DictationController.Phase)
}

/// HUD copy for a final with no words, chosen by what the mic delivered.
///
///     peak ≤ 1 LSB                 "Mic is silent"            dead input or channel
///     loudest 100 ms < 0.003 RMS   "Didn't hear any speech"   quiet room, nothing said
///     speaking level, or unknown   "Couldn't transcribe. Try again"
enum DictationOutputFailure {
    static let silentMic = "Mic is silent"
    static let noSpeech = "Didn't hear any speech"
    static let unreadable = "Couldn't transcribe. Try again"
    /// The engine's speech floor (stt.py `SilenceTracker._MIN_THRESHOLD`):
    /// a take whose every 100 ms chunk sits below it never reaches a model
    /// as speech.
    private static let speechFloorRMS: Float = 0.003

    static func message(for text: String, level: CaptureTakeLevel? = nil) -> String? {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard let level else {
            return unreadable
        }

        // Same silence line as meetings' silent-mic alert.
        if MeetingPCMLevel.isSilent(level.peak) {
            return silentMic
        }
        if level.loudestChunkRMS < speechFloorRMS {
            return noSpeech
        }
        return unreadable
    }

    /// Which cue an empty or failed take earns. "Nothing was heard" is a
    /// result, not a fault, so it must not sound like `error`.
    static func cue(for message: String) -> SoundPlayer.Cue {
        message == silentMic || message == noSpeech ? .noResult : .error
    }
}

/// What a recording take does when its microphone is gone and no other device
/// can continue it.
///
/// Ordinary dictation is the user's own words: what was captured is
/// transcribed and inserted, the same outcome as the recording limit. The
/// other takes are instructions or deliveries, where half a sentence is not a
/// shorter version of the same thing: a truncated edit rewrites the selection,
/// a truncated command drives another app, and a truncated message is sent.
/// Those are dropped, as before.
enum MicrophoneLossPolicy {
    enum Outcome: Equatable {
        case transcribeCaptured
        case cancel
    }

    struct Take: Equatable {
        var isVoiceEdit = false
        var isAction = false
        var isAutoSend = false
        var isExternalRequest = false
    }

    static func outcome(for take: Take) -> Outcome {
        take.isVoiceEdit || take.isAction || take.isAutoSend || take.isExternalRequest
            ? .cancel
            : .transcribeCaptured
    }

    /// Whether a kept take's final may run a spoken command. A take that was
    /// cut off can end on a command's words without being one: "scratch that
    /// idea" stops at "scratch that". Nothing is pressed on its behalf.
    static func commandMayExecute(takeEndedByLoss: Bool) -> Bool {
        !takeEndedByLoss
    }
}

/// Why a take ended without the user stopping it. Shown once the take's own
/// result has left the HUD, so the explanation is not lost under it.
enum TakeEndNotice: Equatable {
    case recordingLimit(seconds: Double)
    /// `keptWords` is false when the microphone left before anything was
    /// said: the notice must not claim a transcript that does not exist.
    case microphoneLost(keptWords: Bool)

    var symbol: String {
        switch self {
        case .recordingLimit: return "clock.badge.exclamationmark"
        case .microphoneLost: return "mic.slash"
        }
    }

    var message: String {
        switch self {
        case .recordingLimit(let seconds):
            return DictationController.recordingLimitMessage(seconds: seconds)
        case .microphoneLost(let keptWords):
            return keptWords
                ? "Microphone disconnected. Kept what you said"
                : "Microphone disconnected"
        }
    }
}

/// What the HUD returns to when a transient notice expires. A notice shown
/// during a take (a microphone switch) must hand the HUD back to the
/// recorder: hiding it would leave a live microphone with nothing on screen.
enum NoticeDismissal {
    static func state(takeStillRecording: Bool) -> HUDState {
        takeStillRecording ? .listening : .hidden(.success)
    }
}

/// Rate-limits non-blocking key-down prewarm requests (V-02) to at most once
/// per interval so accidental taps cannot spam the engine socket.
struct PrewarmThrottle {
    static let minimumInterval: TimeInterval = 1.0
    private(set) var lastSentAt: TimeInterval?

    mutating func shouldSend(at now: TimeInterval, interval: TimeInterval = minimumInterval) -> Bool {
        if let lastSentAt, now - lastSentAt >= 0, now - lastSentAt < interval {
            return false
        }
        lastSentAt = now
        return true
    }
}

/// Decides when an error makes every later engine final unsafe to consume.
/// Normal user dictation keeps its short late-final grace period, but external
/// requests and Voice Edit must fail closed: their final is either API output
/// or a spoken instruction, never ordinary text to auto-paste.
enum LateFinalPolicy {
    static func commandMayExecute(allowAutomaticInsertion: Bool) -> Bool {
        allowAutomaticInsertion
    }

    static func preserveDuringEdit(
        finalSession: String,
        hasPendingEdit: Bool,
        protectedSession: String?
    ) -> Bool {
        hasPendingEdit || protectedSession == finalSession
    }

    static func errorCancelsSession(
        _ failedSession: String,
        editInstructionSession: String?,
        externalRequestSession: String?,
        actionInstructionSession: String?
    ) -> Bool {
        editInstructionSession == failedSession
            || externalRequestSession == failedSession
            || actionInstructionSession == failedSession
    }
}

/// Pure decision policy for Dictate & Send. Keeps auto-send opt-in per session,
/// respects copy-only delivery and blocked email apps, and chooses a safe
/// post-paste settle delay before synthesizing Return.
enum AutoSendPolicy {
    enum Decision: Equatable {
        case send(AutoSendKey)
        case blockedByApp(String)
        case skipped
    }

    static func isBlocked(bundleID: String?, blockedApps: [String]) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        let lowered = bundleID.lowercased()
        return blockedApps.contains { $0.lowercased() == lowered }
    }

    static func decide(
        requested: Bool,
        deliveryMode: DictationDelivery,
        targetBundleID: String?,
        targetAppName: String?,
        blockedApps: [String],
        sendKey: AutoSendKey,
        allowAutomaticInsertion: Bool,
        isVoiceCommand: Bool,
        textIsEmpty: Bool
    ) -> Decision {
        guard requested, allowAutomaticInsertion, !isVoiceCommand, !textIsEmpty,
              deliveryMode != .copyOnly else {
            return .skipped
        }
        if isBlocked(bundleID: targetBundleID, blockedApps: blockedApps) {
            let name = (targetAppName?.isEmpty == false) ? targetAppName! : "this app"
            return .blockedByApp(name)
        }
        return .send(sendKey)
    }

    /// Delay after delivery before pressing Return so Electron/Chromium apps
    /// finish servicing ⌘V before seeing Return. Typing-fallback terminals
    /// complete Unicode keystrokes before the callback and need a shorter beat.
    static func settleDelay(
        targetBundleID: String?,
        typingFallbackApps: [String]
    ) -> TimeInterval {
        if let bundleID = targetBundleID, typingFallbackApps.contains(bundleID) {
            return 0.05
        }
        return 0.11
    }
}

/// Where a take's words go, fixed when the take starts: switching apps
/// mid-take changes neither the app it is formatted for nor where it lands.
///
///     hotkey, menubar ──▶ .frontApp       type into the app in front at start
///     Home's button   ──▶ .clipboardOnly  clipboard only: default mode,
///                                         filed under Velora in History,
///                                         never typed
struct DictationIntent: Equatable {
    enum Delivery: Equatable {
        case frontApp
        case clipboardOnly
    }

    let delivery: Delivery
    /// Velora itself was in front when the take started (the hotkey pressed
    /// over Velora's window), so there was no other app to type into.
    let startedInVelora: Bool
    /// Home's Stop ended the take, so Velora is in front on purpose rather
    /// than because focus moved.
    var stoppedInVelora = false

    /// The app a take is formatted for, logged against and typed into: the
    /// override, else the live front app, else the last one tracked. None
    /// for a clipboard-only take, so its context carries no bundle and the
    /// engine formats it with the default mode.
    func targetApp<App>(override: App?, liveExternal: App?, tracked: App?) -> App? {
        guard delivery == .frontApp else {
            return nil
        }

        return override ?? liveExternal ?? tracked
    }

    /// Whether the final may type anything: into Velora's own text field,
    /// into the target app, or as a spoken Return or undo.
    var mayType: Bool {
        delivery == .frontApp
    }

    /// Whether a final with nowhere to type is a plain copy with a neutral
    /// notice. A take started in another app and finished with Velora in
    /// front keeps the "Focus changed. Copied" warning, since the app it was
    /// meant for is no longer there, unless Home's Stop brought Velora
    /// forward.
    func copiesQuietly(veloraInFront: Bool) -> Bool {
        if delivery == .clipboardOnly {
            return true
        }

        return (startedInVelora || stoppedInVelora) && veloraInFront
    }

    /// The spoken command a final carries, when the take may act on one.
    /// A clipboard-only take presses nothing: "new line" is copied as said.
    func voiceCommand(text: String, raw: String, enabled: Bool) -> VoiceCommand? {
        guard enabled, mayType else {
            return nil
        }

        return VoiceCommand.parse(text: text, raw: raw)
    }

    /// The app a History row names. A clipboard-only take has no target, so
    /// its row names Velora: History shows and filters it, and Stats counts
    /// it, under Velora rather than "Unknown app". Only History gets this;
    /// the engine's context keeps no app, since its name reaches the
    /// cleanup prompt.
    func historyContext(_ context: AppContext?) -> AppContext? {
        guard delivery == .clipboardOnly else {
            return context
        }

        return AppContext(bundleID: DictationRecord.ownBundleID, appName: DictationRecord.ownAppName)
    }
}

/// The finals that end in Velora rather than in another app: typed into
/// Velora's own text field (onboarding's try-it box), or copied with a
/// neutral notice. Anything else is `.targetApp`, for the paste path and
/// its focus checks. The words are already on the clipboard. Only a take
/// started over Velora types there: one meant for Slack never lands in a
/// Velora field that happens to be focused when it ends.
///
///     may type, started and ended in Velora,
///     text field takes it                   ──▶ .typed
///     copiesQuietly                         ──▶ .copied
///     otherwise                             ──▶ .targetApp
enum OwnWindowFinal {
    enum Outcome: Equatable {
        case typed
        case copied
        case targetApp
    }

    /// Runs `recordHistory` once (unless the take already has a row), then
    /// `typed` or `copied`. Only a typed final posts
    /// `.veloraDictationInserted`, which onboarding's Finish waits for.
    static func deliver(
        _ text: String,
        intent: DictationIntent,
        veloraInFront: Bool,
        historyAlreadyRecorded: Bool,
        typeIntoOwnWindow: () -> Bool,
        recordHistory: () -> Void,
        typed: () -> Void,
        copied: () -> Void
    ) -> Outcome {
        let outcome: Outcome
        if intent.mayType, intent.startedInVelora, veloraInFront, typeIntoOwnWindow() {
            outcome = .typed
        } else if intent.copiesQuietly(veloraInFront: veloraInFront) {
            outcome = .copied
        } else {
            return .targetApp
        }

        if StreamTypingFinalPolicy.shouldRecordHistory(alreadyRecorded: historyAlreadyRecorded) {
            recordHistory()
        }
        guard outcome == .typed else {
            copied()
            return outcome
        }

        typed()
        NotificationCenter.default.post(name: .veloraDictationInserted, object: text)
        return outcome
    }
}

enum ErrorRetryIntent: Equatable {
    case dictation
    case voiceEdit
    case proofread

    static func resolve(
        explicit: ErrorRetryIntent?,
        failedSession: String,
        editInstructionSession: String?
    ) -> ErrorRetryIntent {
        if let explicit { return explicit }
        return editInstructionSession == failedSession ? .voiceEdit : .dictation
    }

    func perform(
        dictation: () -> Void,
        voiceEdit: () -> Void,
        proofread: () -> Void
    ) {
        switch self {
        case .dictation: dictation()
        case .voiceEdit: voiceEdit()
        case .proofread: proofread()
        }
    }
}

struct ExternalDictationResult {
    let text: String
    let mode: String?
    let durationMs: Int
}

enum ExternalDictationError: LocalizedError {
    case denied
    case busy
    case unavailable(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .denied: return "The user denied this listening request"
        case .busy: return "Velora is already recording or transcribing"
        case .unavailable(let message): return message
        case .cancelled: return "The listening request was cancelled"
        }
    }
}

/// The full dictation state machine: hotkey → HUD + audio + engine `start` →
/// release → `stop` → `final` event → insert → history. Main-thread only.
///
/// Hotkey semantics (hold mode, docs/SPEC.md):
/// - hold ≥ 0.35 s, release → transcribe (push-to-talk)
/// - short tap (< 0.35 s) → recording locks on immediately;
///   the next tap (or Esc) stops it and transcribes
/// - Esc always cancels cleanly; nothing is inserted
final class DictationController: NSObject {
    private enum EditRequestKind: Equatable {
        case voiceEdit
        case proofread

        var retryIntent: ErrorRetryIntent {
            switch self {
            case .voiceEdit: return .voiceEdit
            case .proofread: return .proofread
            }
        }

        var successNotice: (symbol: String, message: String) {
            switch self {
            case .voiceEdit: return ("wand.and.stars", "Edited")
            case .proofread: return ("text.badge.checkmark", "Spelling and grammar fixed")
            }
        }

        var clipboardNotice: String {
            switch self {
            case .voiceEdit: return "Edited text on clipboard"
            case .proofread: return "Proofread text on clipboard"
            }
        }

        var selectTextPrompt: String {
            switch self {
            case .voiceEdit: return "Select some text first, then speak an edit"
            case .proofread: return "Select some text first, then proofread"
            }
        }
    }

    private enum SelectionCaptureIntent {
        case voiceEdit(locked: Bool)
        case proofread
        case streamTyping(locked: Bool)

        var editKind: EditRequestKind? {
            switch self {
            case .voiceEdit: return .voiceEdit
            case .proofread: return .proofread
            case .streamTyping: return nil
            }
        }
    }

    private static let proofreadInstruction =
        "Fix spelling, punctuation, capitalization, and grammar. "
        + "Preserve meaning, tone, formatting, names, numbers, dates, URLs, and code."
    private static let maximumEditScalars = 8_000
    /// How long the Proofread diff stays up: reading three lines of struck
    /// and inserted words takes longer than a 2.2 s one-line notice.
    private static let diffDisplaySeconds: TimeInterval = 5

    enum RecordingContextPolicy {
        case ordinary
        case action
    }

    private static let actionMayAskForBrowserAutomation = false

    enum Phase: Equatable {
        case idle
        case starting(locked: Bool)
        case recording(locked: Bool)
        case transcribing
        case editing

        /// Short label for log lines.
        var label: String {
            switch self {
            case .idle: return "idle"
            case .starting(let locked): return locked ? "starting(locked)" : "starting(hold)"
            case .recording(let locked): return locked ? "recording(locked)" : "recording(hold)"
            case .transcribing: return "transcribing"
            case .editing: return "editing"
            }
        }
    }

    /// Hold shorter than this is a "tap" (which locks recording on).
    private static let tapThreshold: TimeInterval = 0.35

    enum DelayedEditCaptureRelease: Equatable {
        case lockRecording
        case cancel
    }

    static func delayedEditCaptureRelease(
        heldFor: TimeInterval
    ) -> DelayedEditCaptureRelease {
        heldFor < tapThreshold ? .lockRecording : .cancel
    }
    /// Stop gets the shipped 20-second floor until the engine reports work.
    private static let minimumTranscribeTimeout: TimeInterval = 20
    private static let multiStepSTTSamples = 45 * 16_000
    private static let actionResultTimeout: TimeInterval = 6
    private static let actionOpenTimeout: TimeInterval = 3
    static func progressLabel(stage: String, completed: Int, total: Int) -> String {
        guard total > 0 else { return "Transcribing…" }
        switch stage {
        case "stt":
            let percent = min(100, max(0, Int(Double(completed) / Double(total) * 100)))
            return "Transcribing \(percent)%"
        case "stt_window":
            return "Transcribing \(completed) of \(total)"
        case "cleanup":
            return "Cleaning \(completed) of \(total)"
        case "cleanup_load":
            return "Loading writing model…"
        case "recovery":
            return "Restoring writing model…"
        default:
            return "Transcribing…"
        }
    }

    static func recordingLimitMessage(seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total.isMultiple(of: 3_600) {
            return "\(total / 3_600)-hour dictation limit reached"
        }
        if total >= 3_600 {
            return "\(total / 3_600)h \((total % 3_600) / 60)m dictation limit reached"
        }
        if total.isMultiple(of: 60) {
            return "\(total / 60)-minute dictation limit reached"
        }
        return "\(total)-second dictation limit reached"
    }
    /// Fallback until the first edit phase arrives; each phase then owns its receipt-based bound.
    private static let editTimeout: TimeInterval = 45

    weak var delegate: DictationControllerDelegate?
    /// App-owned foreground capture exclusion (currently meeting recording).
    /// Post-meeting background processing does not block dictation.
    var recordingBlockReason: (() -> String?)?
    /// Bridges active ordinary-dictation recording state (plus any physically
    /// held Push-to-Talk modifier mask) to `HotkeyMonitor` for Send-while-recording.
    var onInRecordingSendStateChanged: ((Bool, UInt64) -> Void)?

    private let config = AppConfig.shared
    private let capture: AudioCapture
    /// The session whose audio `capture.lastTakeLevel` measures.
    private var takeLevelSession: String?
    /// One dead-input rescue per take: a second switch would drop audio the HUD
    /// is already showing as being recorded.
    private var deadInputRescueAttempted = false
    private var prewarmThrottle = PrewarmThrottle()
    /// Owns both playback primitives (the pause coordinator and the volume
    /// ducker) and allows exactly one of them per take.
    private let playback: DictationPlayback
    private let contextTracker: AppContextTracker
    private let hud: HUDPanel
    private let inserter: TextInserter
    private let history: HistoryStore
    private let sounds: SoundPlayer
    private let supervisor: EngineSupervisor
    private let dictionary: DictionaryRepository
    private let micAuthorized: () -> Bool
    // Read secure input at each guard; fake capture tests supply an isolated reader.
    private let secureInputActive: () -> Bool
    private let recordingLimit: () -> Double
    private let now: () -> Date
    private let scheduleGrace: (TimeInterval, @escaping () -> Void) -> Timer
    private var externalInsertionObserver: NSObjectProtocol?

    /// Action Mode stays uninitialized until an action actually starts. Plain
    /// dictation may consult actionsStorage to enforce input exclusion without
    /// paying ledger setup on the hotkey-to-microphone path.
    private var actionsStorage: AgentSessionManager?
    private var actions: AgentSessionManager {
        if let actionsStorage { return actionsStorage }
        // The routing host adds background delivery through Cua. Without an
        // enabled driver, another app is refused instead of brought forward.
        let manager = AgentSessionManager(
            client: supervisor.client,
            host: BackgroundRoutingActionHost(
                system: SystemActionHost(
                    inserter: inserter,
                    shellAccessAllowed: { [config] in config.actionShellAccess }),
                transport: CuaSocketTransport(),
                backgroundEnabled: { [config] in
                    config.backgroundActions && CuaDriver.isInstalled
                }))
        actionsStorage = manager
        return manager
    }
    /// The dictation session whose transcript is a command, not text to insert.
    private var actionSession: String?
    /// The dictation session started with Dictate & Send; pastes and presses Return on finish.
    private var autoSendSession: String?
    /// Set for ordinary dictation takes (excludes Edit, Action, Stream, External, and explicit modes).
    private var ordinaryDictationSession: String?
    /// One mid-recording message split by the Send key (Space) while the mic
    /// stays open for the next message.
    private struct InFlightSendSegment {
        let session: String
        let context: AppContext?
        let deliveryMode: DictationDelivery
        var rawTranscript: String?
        var sttMs: Int?
        let durationMs: Int?
    }
    /// Mid-recording Space-sent segments awaiting their engine `final`.
    private var inFlightSendSegments: [InFlightSendSegment] = []
    /// Serializes paste+Return deliveries so rapid Space taps never interleave
    /// clipboard writes or collide with the final take's insertion.
    private var sendDeliveryQueue: [(@escaping () -> Void) -> Void] = []
    private var deliveringSendSegment = false
    /// How many mid-recording Space sends fired during the current take.
    private var sentSegmentCountInTake = 0
    /// Strict modifier bit(s) held by the hotkey that started the active ordinary take
    /// so `HotkeyMonitor` can mask them when matching bare Space/Return during recording.
    private var activeRecordingHoldModifierMask: UInt64 = 0
    /// Opt-in session whose provisional transcript owns a bounded live draft
    /// at the original text cursor.
    private var streamSession: (
        session: String, draft: LiveStreamDraftSession, mode: String?)?
    /// Keeps a cancelled session alive until any in-flight Unicode delivery
    /// has finished and its still-owned original selection is restored.
    private var streamCancellation: (
        session: String, draft: LiveStreamDraftSession, mode: String?)?
    private struct DeferredStreamFinal {
        let session: String
        let text: String
        let raw: String
        let mode: String?
        let cleanupMs: Int?
        let cleanupApplied: Bool?
        let cleanupWallMs: Int?
        let finalizationMs: Int?
        let audio: String?
        let allowAutomaticInsertion: Bool
    }
    private var deferredStreamFinal: DeferredStreamFinal?
    /// Identity of the CLI request that owns the running action, if any.
    private var actionRequestID: UUID?
    /// Names harvested off the screen while the command was being spoken.
    private var actionScreenNames: [String] = []
    /// The app that was frontmost when the command was spoken. Captured at
    /// session start because Velora's own HUD may take focus afterwards, and
    /// "this window" in a command means the user's window, not ours.
    private var actionOriginApp: NSRunningApplication?
    /// A completion card can activate only the exact bundle captured from
    /// executor evidence, and only after the user clicks that card.
    private var actionResultTarget: (
        id: String,
        target: ActionCompletionTarget
    )?

    private(set) var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            if phase != .transcribing {
                cleanupLabelWork?.cancel()
                cleanupLabelWork = nil
            }
            NSLog("Velora: phase %@ → %@", oldValue.label, phase.label)
            syncInRecordingSendMonitor()
            delegate?.dictationController(self, didChangePhase: phase)
            if phase == .idle {
                schedulePendingRecordingLimitNotice()
                flushDeferredLearnedToastIfPossible()
            }
        }
    }

    private var sessionID = ""
    /// When the transcribe watchdog fired and showed "timed out". A late
    /// `final` is auto-inserted for a grace period; beyond it the result is
    /// preserved in History + clipboard without a surprise paste.
    private var timeoutErrorAt: Date?
    private static let lateFinalGrace: TimeInterval = 15
    private var graceSessionID: String?
    private var graceTimer: Timer?
    private var cancelGraceSessionID: String?
    private var cancelGraceTimer: Timer?
    /// The session the user explicitly cancelled (Esc / stuck-transcribe / error).
    /// A late `final` for this id must be ignored; a `final` for the current
    /// `sessionID` that is NOT this one is always honored, even if `phase`
    /// drifted (e.g. a missed hotkeyUp left us in `.recording`), so a valid
    /// transcription is never silently lost.
    private var cancelledSessionID: String?
    /// The session whose `final` we already inserted. Guards against a stray or
    /// duplicate `final` re-inserting text now that the phase guard is loose.
    private var consumedSessionID: String?
    private var sessionContext: AppContext?
    /// Mode picks, the Retry window, the rule offer, and what the take captured.
    private var modeSwitch = ModeSwitchState()
    #if !VELORA_DISTRIBUTION
    /// Selftest: sees the mode a Retry was asked for.
    var selftestRetryRequested: ((String) -> Void)?
    #endif
    private let ruleLedger = RuleOfferLedger()
    private let clipboardWatcher = ClipboardChangeWatcher()
    private var standbyRead = 0
    private var modesObserver: NSObjectProtocol?
    /// Captured by `startRecording`; the final reads this, never the apps
    /// in front at the time.
    private var sessionIntent = DictationIntent(delivery: .frontApp, startedInVelora: false)
    private var sessionDeliveryPreference: DictationDelivery = .pasteAndKeep
    private var sessionShowsLiveWords = false
    /// The delivery Retry replays: the last start asked for, set before the
    /// refusals that offer Retry. `sessionIntent` is set only once a take
    /// passes them, so a refused Home start would otherwise retry into the
    /// front app, and a refused hotkey press after a Home take clipboard-only.
    // Test seam: readable so selftest can check what Retry replays.
    private(set) var retryDelivery = DictationIntent.Delivery.frontApp
    private var recordingStart: Date?
    /// Speaking time is frozen when capture stops. History and time-saved
    /// metrics must not count STT/cleanup latency as time spent speaking.
    private var recordingDurationMs: Int?
    private var transcribeStartedAt: Date?
    private enum StopStage: String {
        case requested
        case captureDrained = "capture-drained"
        case stopEnqueued = "stop-enqueued"
        case finalReceived = "final-received"
        case clipboardStaged = "clipboard-staged"
        case inserted
    }
    // Monotonic receipts separate drain, engine work, and delivery latency.
    private var stopTiming: (session: String, uptime: TimeInterval)?
    private var activeTranscribeTimeout = minimumTranscribeTimeout
    private var transcribeSleeping = false
    private var lastSTTProgressPercent = 0
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var autoStopLimitSeconds: Double?
    private var recordingLimitTimer: Timer?
    private var recordingLimitStoppedSessionID: String?
    private var pendingTakeEndNotice: TakeEndNotice?
    /// The take whose microphone disappeared with nothing to continue on.
    /// Kept until the next take starts, not cleared by the take's final:
    /// every path that delivers that final asks it before running a command.
    private var microphoneLostSessionID: String?
    private var recordingLimitNoticeScheduled = false
    private var hotkeyDownAt: Date?
    /// A hold-to-talk release can arrive while macOS is still negotiating a
    /// Bluetooth input route. Finish immediately once capture becomes ready.
    private var stopAfterCaptureStarts = false
    private var rawTranscript: String?
    /// STT decode latency from this session's `transcript` event, persisted
    /// with the history row (the live `final` event doesn't carry it).
    private var sttMs: Int?
    private var failedWindowCount = 0
    private var failedWindowS = 0.0
    private var transcribeTimer: Timer?
    private var captureStartTimer: Timer?
    /// When set, the error HUD's action button runs this instead of retrying
    /// dictation (e.g. "Open Settings" for a missing Accessibility grant).
    private var errorRetryAction: (() -> Void)?
    /// Default Retry routing when no one-off action overrides the button.
    private var errorRetryIntent: ErrorRetryIntent = .dictation
    /// A menubar "Reformat Last as…" round-trip in flight: the history row and
    /// the app to paste the re-formatted result back into.
    private var pendingReformat: (id: Int64, bundleID: String?)?
    /// Audio-only crash recoveries being reprocessed into their durable
    /// History rows. They never enter the live final or insertion path.
    private var interruptedRows: [Int64: String] = [:]
    private var recoveryStallRestarts: [Int64: Int] = [:]
    private static let maxRecoveryRestarts = 2
    private var terminationSession: String?
    private var terminationCompletion: (() -> Void)?
    private var terminationTimer: Timer?
    private var stopEnqueuedSession: String?
    private static let terminationSealTimeout: TimeInterval = 2

    var terminationWatchdogDelay: TimeInterval {
        guard phase == .idle else { return 0 }
        let pendingWrites = history.pendingWriteCount
        guard pendingWrites > 0 else { return 0 }
        return HistoryDurabilityPolicy.quitWatchdogTimeout(
            pendingWrites: pendingWrites)
    }

    /// Safe Voice Edit: the recording session whose transcript is an edit
    /// INSTRUCTION for `selection`, not text to paste.
    private var editSession: (
        session: String, selection: ScreenTextSelection, bundleID: String?)?
    /// Physical-input generation when the edit recording stopped: the last
    /// legitimate input before a clipboard-captured edit is pasted back.
    private var editStopGeneration: UInt64?
    /// The engine `edit_text` round-trip in flight after an edit session's
    /// final: verify-and-replace happens when `edited` comes back.
    /// `inputGeneration` is the physical-input generation when Proofread
    /// read an Accessibility selection; nil for Voice Edit, whose recording
    /// can hide a click.
    private var pendingEdit: (
        id: String, selection: ScreenTextSelection, bundleID: String?,
        kind: EditRequestKind, inputGeneration: UInt64?)?
    /// Direct proofreading can start after a dictation timeout. Keep that
    /// session history-only even after the edit request itself has completed.
    private var protectedLateFinalSessionID: String?
    /// Sublime selection capture and replacement use its plugin host, never
    /// the app's main thread. IDs make late callbacks one-shot and ignorable.
    private var sublimeCaptureID: UUID?
    private var clipboardCaptureInFlight = false
    private var clipboardCaptureIntent: SelectionCaptureIntent?
    private var clipboardCaptureReleasedBeforeStart = false
    private var sublimeCaptureIntent: SelectionCaptureIntent?
    private var sublimeCaptureReleasedBeforeStart = false
    private var sublimeApplyID: UUID?
    private var sublimeApplyingToken: SublimeTextSelectionToken?
    private let sublimeQueue = DispatchQueue(
        label: "com.velora.sublime-voice-edit",
        qos: .userInitiated)
    /// Self-contained watchdog for the edit round-trip — kept separate from
    /// the dictation transcribe timer so an unrelated failure's showError
    /// never discards a valid in-flight edit.
    private var editTimer: Timer?
    private var editDeadline = EditDeadline()
    private var cleanupLabelWork: DispatchWorkItem?
    private static let cleanupLabelDelay: TimeInterval = 1

    /// The last successful insertion, for the "scratch that" voice command —
    /// undo is only offered into the SAME app, shortly after.
    private var lastInsertion: (bundleID: String?, at: Date)?
    private static let undoWindow: TimeInterval = 180
    /// One-shot context is consumed at stop without waiting for AX or Vision.
    private let glossarySession = ContextGlossarySession()
    private let contextQueue = DispatchQueue(label: "com.velora.context", qos: .userInitiated)
    /// Learning loop: what we last inserted, so a later edit can be diffed into
    /// a learned correction. `session` keys the history row's quality
    /// observation (the async insert never reports a rowid).
    private var pendingLearning: (
        element: AXUIElement, inserted: String, insertedTokens: Set<String>, session: String)?
    /// Deferred re-check for apps whose fields do not emit AX value changes.
    private var learningRecheckTimer: Timer?
    /// Long enough for the user to notice and fix a misheard word; short enough
    /// that the field usually still exists when we re-read it.
    private static let learningRecheckDelay: TimeInterval = 60
    /// Real-time path: an AX value-change watch on the pasted-into field, so an
    /// edit is learned seconds after the user makes it (the timer above stays
    /// as the fallback for apps whose fields don't emit value changes).
    private let editWatcher = EditWatcher()
    private var editDebounceTimer: Timer?
    /// Quiet period after the last observed keystroke before diffing — the
    /// user has likely finished fixing the word.
    private static let editDebounce: TimeInterval = 2.0
    /// Learning is scoped to bounded fields: both the controller and diff stop
    /// after the same number of normalized tokens.
    private static let learningMaxTokens = CorrectionDiff.maxTokens
    /// A committed correction may arrive while recording or while a higher
    /// priority HUD result is visible. Keep only the newest deferred toast.
    private var deferredLearnedToast: (wrong: String, right: String)?
    /// One externally requested dictation may be active at a time. It remains
    /// tied to the exact engine session approved by the user, so a late or
    /// foreign event can never satisfy the requester.
    private var externalRequest: (
        requestID: UUID,
        session: String,
        completion: (Result<ExternalDictationResult, ExternalDictationError>) -> Void
    )?
    private var externalApproval: (
        requestID: UUID,
        alertToken: UUID,
        completion: (Result<ExternalDictationResult, ExternalDictationError>) -> Void
    )?
    /// Terminal lifecycle gate. Once AppKit begins quitting, neither a queued
    /// consent response nor a late menu/hotkey event may reopen the microphone.
    private var terminating = false

    init(
        supervisor: EngineSupervisor,
        contextTracker: AppContextTracker,
        hud: HUDPanel,
        history: HistoryStore,
        sounds: SoundPlayer,
        dictionary: DictionaryRepository,
        pasteboard: NSPasteboard = .general,
        capture: AudioCapture = AudioCapture(),
        mediaPlayback: MediaPlaybackCoordinator = MediaPlaybackCoordinator(),
        outputDucking: OutputDuckingController = OutputDuckingController(),
        audioMuffle: AudioMuffleControlling = AudioMuffleFactory.makeDefault(),
        micAuthorized: @escaping () -> Bool = {
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        },
        secureInputActive: @escaping () -> Bool = { SecureInput.isActive },
        recordingLimit: @escaping () -> Double = {
            AppConfig.shared.portableEngineSettings.maximumRecordingSeconds
        },
        now: @escaping () -> Date = Date.init,
        scheduleGrace: @escaping (TimeInterval, @escaping () -> Void) -> Timer = {
            delay, action in Timer.scheduledTimer(withTimeInterval: delay, repeats: false) {
                _ in action()
            }
        }
    ) {
        self.supervisor = supervisor
        self.contextTracker = contextTracker
        self.hud = hud
        self.history = history
        self.sounds = sounds
        self.dictionary = dictionary
        self.capture = capture
        self.playback = DictationPlayback(
            media: mediaPlayback, ducking: outputDucking, muffle: audioMuffle)
        self.micAuthorized = micAuthorized
        self.secureInputActive = secureInputActive
        self.recordingLimit = recordingLimit
        self.now = now
        self.scheduleGrace = scheduleGrace
        self.inserter = TextInserter(pasteboard: pasteboard)
        super.init()
        ModeApplicationIndex.shared.reload()
        externalInsertionObserver = NotificationCenter.default.addObserver(
            forName: .veloraExternalTextInsertion, object: nil, queue: .main
        ) { [weak self] _ in
            self?.inserter.resetContinuationContext()
        }
        // Sleep is not decode time. Resume from the last engine-announced
        // bound so a long job does not time out as soon as the Mac wakes.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.suspendTranscribeWatchdog()
        }
        wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.resumeTranscribeWatchdog()
        }
        hud.model.onRetry = { [weak self] in self?.retryFromError() }
        wireModeSwitching()
        hud.model.onActionTargetOpen = { [weak self] id in
            self?.openActionTarget(id: id)
        }
        // The direct device adapter reports runtime interruption or removal;
        // a failed microphone cannot leave a silent "recording" HUD alive.
        capture.onDeviceLost = { [weak self] reason in
            guard let self else { return }
            guard case .starting = self.phase else {
                guard self.isRecording else { return }
                self.microphoneLostWhileRecording(reason)
                return
            }
            self.supervisor.send(["cmd": "cancel", "session": self.sessionID])
            self.cancelledSessionID = self.sessionID
            self.showError("Microphone could not start")
        }
    }

    deinit {
        if let modesObserver { NotificationCenter.default.removeObserver(modesObserver) }
        glossarySession.cancel()
        if let externalInsertionObserver {
            NotificationCenter.default.removeObserver(externalInsertionObserver)
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// User-owned foreground work that an updater relaunch must not cancel.
    /// Edit-learning timers are intentionally excluded: their durable input
    /// is already saved and they are safe to resume on a later edit.
    var hasUserOperationInFlight: Bool {
        phase != .idle
            || history.hasPendingWrites
            || pendingReformat != nil
            || pendingEdit != nil
            || sublimeCaptureID != nil
            || sublimeApplyID != nil
            || externalApproval != nil
            || streamCancellation != nil
            // An action drives other apps' windows; relaunching Velora
            // underneath a half-run plan would strand it mid-message.
            || actionsStorage?.isRunning == true
    }

    // MARK: - Menubar entry point

    /// Menubar "Start/Stop Dictation" — always toggle semantics.
    func toggleFromMenu() {
        switch phase {
        case .idle:
            startRecording(locked: true)
        case .starting:
            cancel()
        case .recording:
            stopAndTranscribe()
        case .transcribing, .editing:
            break
        }
    }

    // MARK: - Action Mode

    /// Plan (and optionally carry out) one spoken command.
    ///
    /// The frontmost app is snapshotted BEFORE anything of Velora's can take
    /// focus: the planner's whole job is deciding what "this window" and "the
    /// app I'm in" mean, and by the time a plan comes back the answer may have
    /// changed.
    func performAction(
        command: String,
        execute: Bool,
        allowSend: Bool = false,
        requestID: UUID? = nil,
        completion: @escaping (Result<[String: Any], ControlFailure>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !terminating else {
            completion(.failure(ControlFailure(
                code: "app_unavailable", message: "Velora is shutting down")))
            return
        }
        guard !StreamInteractionGate.actionRequestIsBusy(
            phaseIsIdle: phase == .idle,
            cancellationInFlight: streamCancellation != nil,
            actionIsRunning: actionsStorage?.isRunning == true
        ) else {
            completion(.failure(ControlFailure(
                code: "busy", message: "Velora is busy right now")))
            return
        }
        if execute {
            guard Permissions.accessibilityGranted, TextInserter.canPostEvents else {
                completion(.failure(ControlFailure(
                    code: "permission_required",
                    message: "Action Mode needs Accessibility permission to control apps")))
                return
            }
            guard !secureInputActive() else {
                completion(.failure(ControlFailure(
                    code: "secure_input",
                    message: "A password field is active; keystrokes are blocked")))
                return
            }
            playback.restoreBeforeAction()
        }
        let frontmost = contextTracker.frontmost ?? NSWorkspace.shared.frontmostApplication
        let context = ActionContextSnapshot.capture(
            frontmost: frontmost,
            windowTitle: ScreenContext.windowTitle(of: frontmost),
            selection: ScreenContext.selectedText(of: frontmost)?.text ?? "",
            screenNames: ScreenContext.visibleNames(of: frontmost),
            pageURL: actionPageURL(of: frontmost),
            shellAccessEnabled: config.actionShellAccess,
            brainBackend: config.actionBrainBackend)

        actionRequestID = requestID
        let progressHandler: ((ActionProgress) -> Void)? = execute
            ? { [weak self] progress in self?.showActionProgress(progress) }
            : nil
        if execute { showActionProgress(.readingScreen) }
        actions.perform(
            transcript: command, context: context, execute: execute,
            allowSend: allowSend, progress: progressHandler
        ) { [weak self] result in
            self?.actionRequestID = nil
            if execute { self?.showControlActionResult(result) }
            switch result {
            case .planned(let plan):
                // The harvested names are reported so a wrong-name plan can be
                // diagnosed: an empty list means the target app's window was
                // never read, which is a different bug from the model ignoring
                // the names it was given.
                var payload = plan.payload
                payload["screen_names"] = context.screenNames
                completion(.success(["ok": true, "executed": false, "plan": payload]))
            case .needsSendApproval(let plan):
                completion(.failure(ControlFailure(
                    code: "send_not_allowed",
                    message: "This plan sends a message. Re-run with --allow-send if "
                        + "that is what you want: " + plan.describedSteps.joined(separator: " → "))))
            case .completed, .ready, .performedUnverified:
                guard let payload = result.controlSuccessPayload(execute: execute) else {
                    completion(.failure(ControlFailure(
                        code: "action_failed", message: "Action result was unavailable")))
                    return
                }
                completion(.success(payload))
            case .cancelled:
                completion(.failure(ControlFailure(
                    code: "cancelled", message: "The action was cancelled")))
            case .failed(let reason, let trace):
                completion(.failure(ControlFailure(
                    code: "action_failed",
                    message: trace.isEmpty ? reason
                        : "\(reason) [\(trace.joined(separator: " → "))]")))
            }
        }
    }

    /// Page URL for the action planner's first-turn context — browsers only,
    /// same policy as the per-turn observation.
    static func actionPageURL(
        bundleID: String?,
        axURL: () -> URL?,
        chromiumURL: (_ askUserIfNeeded: Bool) -> URL?
    ) -> String {
        guard ActionRuntimePolicy.isBrowserBundle(bundleID) else { return "" }
        if BrowserPage.usesAppleScript(bundleID) {
            return chromiumURL(
                actionMayAskForBrowserAutomation)?.absoluteString ?? ""
        }
        return axURL()?.absoluteString ?? ""
    }

    private func actionPageURL(of app: NSRunningApplication?) -> String {
        Self.actionPageURL(
            bundleID: app?.bundleIdentifier,
            axURL: { ScreenContext.pageURL(of: app, deep: true) },
            chromiumURL: { askUserIfNeeded in
                guard !askUserIfNeeded else { return nil }
                return BrowserPage.cachedInfo(
                    bundleID: app?.bundleIdentifier)?.url
            })
    }

    static func recordingEntities(
        policy: RecordingContextPolicy,
        read: () -> [ContextEntity]
    ) -> [ContextEntity] {
        if case .action = policy { return [] }
        return read()
    }

    static func gathersRichRecordingEntities(
        policy: RecordingContextPolicy
    ) -> Bool {
        if case .action = policy { return false }
        return true
    }

    /// Every executing Action surface—including local CLI/agent requests—uses
    /// the same persistent progress capsule. External actions should be at
    /// least as visible and cancellable as a command spoken through the
    /// Action hotkey; dry-run planning remains silent.
    private func showActionProgress(_ progress: ActionProgress) {
        hud.transition(to: .notice(
            symbol: "wand.and.stars", message: progress.hudMessage))
    }

    private func showControlActionResult(_ result: ActionResult) {
        if let notice = result.voiceCompletionNotice {
            showActionResult(notice)
            return
        }
        switch result {
        case .planned:
            showNotice(symbol: "checkmark.circle", message: "Planned")
        case .needsSendApproval:
            showNotice(symbol: "hand.raised", message: "Send approval needed")
        case .cancelled:
            showNotice(symbol: "xmark.circle", message: "Action cancelled")
        case .failed(let reason, _):
            showError(String(reason.prefix(80)))
        case .completed, .ready, .performedUnverified:
            break
        }
    }

    /// Cancels the running action. With a `requestID`, only the action that
    /// request started — a client that was refused as busy must not be able to
    /// cancel the plan it lost the race to.
    func cancelAction(requestID: UUID? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let requestID, actionRequestID != requestID { return }
        actionsStorage?.cancel()
    }

    /// Runs a command spoken through the Action hotkey. Unlike the CLI path
    /// this always executes — the user held a dedicated key and spoke an
    /// instruction, which is the consent.
    private func runVoiceAction(_ command: String) {
        let origin = actionOriginApp
        actionOriginApp = nil
        guard !command.isEmpty else {
            showError("Didn't catch a command")
            return
        }
        guard !secureInputActive() else {
            showError("Password field. Action stopped")
            return
        }
        playback.restoreBeforeAction()
        let names = actionScreenNames
        actionScreenNames = []
        let context = ActionContextSnapshot.capture(
            frontmost: origin,
            windowTitle: ScreenContext.windowTitle(of: origin),
            selection: ScreenContext.selectedText(of: origin)?.text ?? "",
            screenNames: names,
            pageURL: actionPageURL(of: origin),
            shellAccessEnabled: config.actionShellAccess,
            brainBackend: config.actionBrainBackend)
        showActionProgress(.readingScreen)
        NSLog("Velora: voice action — %@", command)
        // allowSend: holding the Action hotkey and speaking the command is the
        // consent. Esc aborts while it runs.
        actions.perform(
            transcript: command, context: context,
            execute: true, allowSend: true,
            progress: { [weak self] progress in
                self?.showActionProgress(progress)
            }
        ) { [weak self] result in
            guard let self else { return }
            if let notice = result.voiceCompletionNotice {
                self.showActionResult(notice)
                return
            }
            switch result {
            case .planned, .needsSendApproval:
                self.showNotice(symbol: "checkmark.circle", message: "Planned")
            case .cancelled:
                self.showNotice(symbol: "xmark.circle", message: "Action cancelled")
            case .failed(let reason, _):
                self.showError(String(reason.prefix(80)))
                self.hud.model.retryTitle = "Retry Action"
                self.errorRetryAction = { [weak self] in
                    guard let self else { return }
                    let app = NSWorkspace.shared.frontmostApplication
                    self.actionOriginApp = app
                    self.actionScreenNames = ScreenContext.visibleNames(of: app)
                    self.runVoiceAction(command)
                }
            case .completed, .ready, .performedUnverified:
                break
            }
        }
    }

    /// Agent/CLI entry point. Every request requires a fresh native approval;
    /// the global Settings toggle only exposes the capability and is not
    /// treated as microphone consent. Approved sessions use the normal visible
    /// HUD/sounds and are stopped by the user's usual hotkey, menu item, or Esc.
    func requestExternalDictation(
        mode: String?,
        requestID: UUID,
        completion: @escaping (Result<ExternalDictationResult, ExternalDictationError>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !terminating else {
            completion(.failure(.unavailable("Velora is shutting down")))
            return
        }
        guard externalRequest == nil, externalApproval == nil, phase == .idle else {
            completion(.failure(.busy))
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Allow a local agent to listen?"
        alert.informativeText = "Velora will visibly record one dictation and return its transcript to the requesting process. It will not paste text or read your screen."
        if let mode, !mode.isEmpty {
            alert.informativeText += "\n\nFormatting mode: \(mode)"
        }
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Deny")
        let alertToken = VisibleAlert.present(alert) { [weak self] response in
            guard let self else {
                completion(.failure(.unavailable("Velora is shutting down")))
                return
            }
            guard self.externalApproval?.requestID == requestID else { return }
            self.externalApproval = nil
            guard !self.terminating else {
                completion(.failure(.cancelled))
                return
            }
            guard response == .alertFirstButtonReturn else {
                completion(.failure(.denied))
                return
            }
            guard self.startRecording(
                locked: true, explicitMode: mode, external: true
            ) else {
                completion(.failure(.unavailable(
                    "Velora could not start the approved recording")))
                return
            }
            self.externalRequest = (
                requestID: requestID, session: self.sessionID, completion: completion)
        }
        externalApproval = (
            requestID: requestID, alertToken: alertToken, completion: completion)
    }

    /// Cancels either an unapproved prompt or the exact approved session. Used
    /// by the local socket timeout so a disconnected caller can never leave a
    /// consent dialog wedged or a microphone recording running.
    func cancelExternalRequest(_ requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let approval = externalApproval, approval.requestID == requestID {
            externalApproval = nil
            approval.completion(.failure(.cancelled))
            VisibleAlert.dismiss(approval.alertToken)
            return
        }
        if externalRequest?.requestID == requestID { cancel() }
    }

    /// Revokes the capability itself, not just a socket request. Normal
    /// user-started dictation is left alone; pending consent and an approved
    /// agent-owned microphone session are cancelled immediately.
    func revokeExternalAccess() {
        dispatchPrecondition(condition: .onQueue(.main))
        if let approval = externalApproval {
            externalApproval = nil
            approval.completion(.failure(.cancelled))
            VisibleAlert.dismiss(approval.alertToken)
        }
        if externalRequest != nil {
            if phase != .idle {
                cancel()
            } else if let request = externalRequest {
                externalRequest = nil
                request.completion(.failure(.cancelled))
            }
        }
    }

    /// Drains the final microphone tail and asks the engine to seal its spool
    /// before AppKit tears either process down. Recovery is History-only on the
    /// next launch; this path never marks the session as an explicit cancel.
    func preserveForTermination(completion: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !terminating else {
            completion()
            return
        }
        terminating = true
        protectedLateFinalSessionID = nil
        clearSublimeCapture()
        cancelSublimeApply()
        cancelStreamDraft()
        if let approval = externalApproval {
            externalApproval = nil
            approval.completion(.failure(.cancelled))
            VisibleAlert.dismiss(approval.alertToken)
        }
        if let request = externalRequest {
            externalRequest = nil
            request.completion(.failure(.cancelled))
        }
        editSession?.selection.discardMutableIdentity()
        editSession = nil
        if let pending = pendingEdit {
            pending.selection.discardMutableIdentity()
            supervisor.send(["cmd": "edit_cancel", "id": pending.id])
            pendingEdit = nil
        }
        editTimer?.invalidate()
        editTimer = nil
        editDeadline.clear()
        if phase == .editing { phase = .idle }

        guard phase != .idle else {
            playback.restoreForTermination()
            guard history.hasPendingWrites else {
                completion()
                return
            }

            let drainingSession = sessionID
            beginTermination(session: drainingSession, completion: completion)
            armTerminationTimer(
                after: HistoryDurabilityPolicy.quitDrainTimeout(
                    pendingWrites: history.pendingWriteCount))
            history.drain { [weak self] in
                DispatchQueue.main.async {
                    guard let self,
                          self.terminationSession == drainingSession else {
                        return
                    }
                    self.finishTermination()
                }
            }
            return
        }
        let terminatingSession = sessionID
        beginTermination(session: terminatingSession, completion: completion)

        // `.transcribing` begins before AudioCapture finishes flushing its
        // tail. Arm the bounded wait only after that callback enqueues stop.
        guard phase != .transcribing else {
            playback.restoreForTermination()
            if stopEnqueuedSession == terminatingSession {
                armTerminationTimer()
            }
            return
        }

        let interruptedSession = terminatingSession
        capture.stop { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.terminationSession == interruptedSession else { return }
                self.playback.restoreForTermination()
                self.supervisor.send([
                    "cmd": "interrupt", "session": interruptedSession,
                ])
                self.armTerminationTimer()
            }
        }
    }

    private func beginTermination(
        session: String, completion: @escaping () -> Void
    ) {
        terminationSession = session
        terminationCompletion = completion
    }

    private func armTerminationTimer(
        after timeout: TimeInterval = DictationController.terminationSealTimeout
    ) {
        guard terminationSession != nil, terminationTimer == nil else { return }
        terminationTimer = Timer.scheduledTimer(
            withTimeInterval: timeout, repeats: false
        ) { [weak self] _ in
            NSLog("Velora: termination persistence timed out")
            self?.finishTermination()
        }
    }

    /// Idempotent fallback for applicationWillTerminate. Once preservation
    /// started, a later lifecycle callback must not turn it into deletion.
    func cancelForTermination() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !terminating else {
            playback.restoreForTermination()
            return
        }
        preserveForTermination {}
    }

    private func finishTermination() {
        dispatchPrecondition(condition: .onQueue(.main))
        terminationTimer?.invalidate()
        terminationTimer = nil
        terminationSession = nil
        let completion = terminationCompletion
        terminationCompletion = nil
        playback.restoreForTermination()
        completion?()
    }

    // MARK: - Reformat last (menubar quick-override, off the hot path)

    private func recoverInterrupted(
        session: String, audio: String, durationS: Double
    ) {
        guard !session.isEmpty, !audio.isEmpty, durationS.isFinite,
              AppConfig.archivedAudioURL(name: audio) != nil,
              let record = history.ensureInterrupted(
                session: session, audio: audio,
                durationMs: max(0, Int(durationS * 1_000)))
        else {
            NSLog("Velora: rejected interrupted dictation session=%@ audio=%@", session, audio)
            return
        }
        if !record.final.isEmpty {
            supervisor.send(["cmd": "ack_interrupted", "session": session])
            return
        }
        if recoveryStallRestarts[record.id, default: 0] >= Self.maxRecoveryRestarts {
            showNotice(symbol: "waveform.badge.exclamationmark",
                       message: "Audio saved. Retry in History")
            return
        }
        guard interruptedRows[record.id] == nil else { return }
        interruptedRows[record.id] = session
        let requestID = UUID().uuidString
        if StorageRetention.shared.isConfigured { StorageRetention.shared.protectClip(audio, owner: requestID) }
        supervisor.send([
            "cmd": "reprocess", "audio": audio, "id": record.id,
            "recovery": true, "request_id": requestID,
        ])
        NSLog("Velora: recovering interrupted dictation session=%@", session)
    }

    /// Built-in modes offered in the "Reformat Last as…" menu.
    static let reformatModes = ["Default", "Message", "Email", "Note", "Code", "Raw"]

    /// Re-runs the most recent dictation's cleanup under a different mode and
    /// pastes the result back into the app it came from. Reuses the History
    /// reprocess round-trip — never touches the live dictation hot path, so it
    /// costs nothing per dictation (addresses the "override must stay fast"
    /// requirement: the mode choice happens after the fact, not before cleanup).
    func reformatLast(mode: String) {
        guard let record = history.recent(limit: 1).first, let audio = record.audioPath,
              let audioURL = AppConfig.archivedAudioURL(name: audio),
              FileManager.default.fileExists(atPath: audioURL.path)
        else {
            showError("No recent dictation to reformat")
            return
        }
        pendingReformat = (record.id, record.targetBundleID)
        let requestID = UUID().uuidString
        if StorageRetention.shared.isConfigured { StorageRetention.shared.protectClip(audio, owner: requestID) }
        var cmd: [String: Any] = ["cmd": "reprocess", "audio": audio, "id": record.id, "mode": mode]
        cmd["request_id"] = requestID
        if let bundleID = record.targetBundleID { cmd["bundle_id"] = bundleID }
        if let appName = record.targetAppName { cmd["app_name"] = appName }
        supervisor.send(cmd)
        NSLog("Velora: reformat last id=%lld as %@", record.id, mode)
    }

    // MARK: - Safe Voice Edit (selection + spoken instruction)

    /// Begins an edit session: captures the current selection, then records a
    /// spoken instruction using the normal dictation state machine. The
    /// transcript is diverted in the `.final` handler — it is an instruction,
    /// never pasted text. Scope safety is structural: only the captured
    /// selection can ever be replaced, and only in its origin app.
    func beginEditSession(locked: Bool) {
        guard phase == .idle else { return }
        guard config.voiceEdit else { return }
        guard !secureInputActive() else {
            showEditStartError("Secure field. Can't edit")
            return
        }
        guard sublimeApplyID == nil else {
            showNotice(symbol: "hourglass", message: "Finishing edit")
            return
        }
        guard pendingEdit == nil else {
            showNotice(symbol: "hourglass", message: "Current edit is still finishing")
            return
        }
        guard sublimeCaptureID == nil else { return }
        let inputGeneration = UserInputActivity.selectionSnapshot()
        // Read the live owner first. The activation observer is intentionally
        // cached and can trail a just-focused editor by one run-loop turn.
        let app = NSWorkspace.shared.frontmostApplication
            ?? contextTracker.frontmost
        if let app, SublimeTextSelectionBridge.supports(app) {
            beginSublimeEditCapture(
                app: app,
                intent: .voiceEdit(locked: locked),
                inputGeneration: inputGeneration)
            return
        }
        guard let selected = ScreenContext.selectedText(of: app) else {
            beginClipboardCapture(app: app, intent: .voiceEdit(locked: locked))
            return
        }
        startCapturedEdit(
            selected,
            app: app,
            locked: locked)
    }

    /// Proofreads the exact current selection in one step. This path never
    /// starts audio capture or invokes the speech model.
    private func beginProofreadSession() {
        guard config.proofreadEnabled, !terminating else { return }
        guard !StreamInteractionGate.selectionEditIsBusy(
            phaseIsIdle: phase == .idle,
            cancellationInFlight: streamCancellation != nil,
            actionIsRunning: actionsStorage?.isRunning == true
        ) else {
            showNotice(symbol: "hourglass", message: "Velora is busy")
            return
        }
        if !sessionID.isEmpty {
            protectedLateFinalSessionID = sessionID
        }
        guard !secureInputActive() else {
            showProofreadStartError("Secure field. Can't proofread")
            return
        }
        guard supervisor.isReady else {
            showProofreadStartError(
                supervisor.loadingStatus ?? "Writing engine is starting…")
            return
        }
        guard sublimeApplyID == nil else {
            showNotice(symbol: "hourglass", message: "Finishing edit")
            return
        }
        guard pendingEdit == nil else {
            showNotice(symbol: "hourglass", message: "Current edit is still finishing")
            return
        }
        guard sublimeCaptureID == nil else { return }

        let inputGeneration = UserInputActivity.selectionSnapshot()
        let app = NSWorkspace.shared.frontmostApplication
            ?? contextTracker.frontmost
        if let app, SublimeTextSelectionBridge.supports(app) {
            beginSublimeEditCapture(
                app: app,
                intent: .proofread,
                inputGeneration: inputGeneration)
            return
        }
        guard let selected = ScreenContext.selectedText(of: app) else {
            beginClipboardCapture(app: app, intent: .proofread)
            return
        }
        startCapturedProofread(
            selected, app: app, inputGeneration: inputGeneration)
    }

    /// Selection capture for apps whose Accessibility tree exposes no
    /// selection — Chrome, for any web page. Velora asks the app to copy,
    /// reads the pasteboard, and puts the user's clipboard back. Such a
    /// selection has no range identity, so the result is later pasted over
    /// whatever is selected, guarded by the frontmost app rather than an AX
    /// range; a static page ignores the paste and the result stays on the
    /// clipboard.
    private func beginClipboardCapture(
        app: NSRunningApplication?,
        intent: SelectionCaptureIntent
    ) {
        guard let kind = intent.editKind else { return }
        guard let app, Permissions.accessibilityGranted, TextInserter.canPostEvents,
              !ScreenContext.selectionKnownEmpty(of: app)
        else {
            showSelectionStartError(kind.selectTextPrompt, kind: kind)
            return
        }
        guard !clipboardCaptureInFlight else { return }
        clipboardCaptureInFlight = true
        clipboardCaptureIntent = intent
        clipboardCaptureReleasedBeforeStart = false
        veloraLog(
            "Velora: selection unavailable via AX in "
                + (app.bundleIdentifier ?? "unknown") + " — capturing via clipboard")
        inserter.captureSelectionViaClipboard { [weak self] text in
            guard let self else { return }
            // Hold-mode release during the capture may have changed the
            // intent (a tap locks the recording) or cancelled it.
            let intent = self.clipboardCaptureIntent ?? intent
            let releasedBeforeStart = self.clipboardCaptureReleasedBeforeStart
            self.clipboardCaptureInFlight = false
            self.clipboardCaptureIntent = nil
            self.clipboardCaptureReleasedBeforeStart = false
            guard self.phase == .idle,
                  NSWorkspace.shared.frontmostApplication?
                      .processIdentifier == app.processIdentifier
            else {
                veloraLog("Velora: clipboard capture dropped — app or phase changed")
                return
            }
            guard let text else {
                self.showSelectionStartError(kind.selectTextPrompt, kind: kind)
                return
            }
            // The paste guard's baseline is read after ⌘C, not before: the
            // system can flag Velora's own synthetic key as user input and
            // bump the generation (see the tap-disabled handling in
            // HotkeyMonitor), which would silently void every capture.
            let selected = ScreenTextSelection(
                text: text,
                element: AXUIElementCreateApplication(app.processIdentifier),
                identity: .clipboardCapture(
                    inputGeneration: UserInputActivity.selectionSnapshot()),
                isEditable: true)
            switch intent {
            case .voiceEdit(let locked):
                if releasedBeforeStart {
                    self.showEditStartError("Selection timed out. Try again")
                    return
                }
                self.startCapturedEdit(selected, app: app, locked: locked)
            case .proofread:
                self.startCapturedProofread(selected, app: app)
            case .streamTyping:
                break
            }
        }
    }

    private func beginSublimeEditCapture(
        app: NSRunningApplication,
        intent: SelectionCaptureIntent,
        inputGeneration: UInt64
    ) {
        let captureID = UUID()
        sublimeCaptureID = captureID
        sublimeCaptureIntent = intent
        sublimeCaptureReleasedBeforeStart = false
        sublimeQueue.async { [weak self] in
            let result = SublimeTextSelectionBridge.capture(of: app)
            DispatchQueue.main.async {
                guard let self, self.sublimeCaptureID == captureID else {
                    if case .success(let capture) = result {
                        capture.token.discard()
                    }
                    return
                }
                guard let captureIntent = self.sublimeCaptureIntent else {
                    if case .success(let capture) = result {
                        capture.token.discard()
                    }
                    self.clearSublimeCapture()
                    return
                }
                guard let captureKind = captureIntent.editKind else {
                    if case .success(let capture) = result {
                        capture.token.discard()
                    }
                    self.clearSublimeCapture()
                    return
                }
                let releasedBeforeStart =
                    self.sublimeCaptureReleasedBeforeStart
                self.clearSublimeCapture()
                guard self.phase == .idle,
                      inputGeneration == UserInputActivity.selectionSnapshot(),
                      self.actionsStorage?.isRunning != true,
                      NSWorkspace.shared.frontmostApplication?
                          .processIdentifier == app.processIdentifier
                else {
                    if case .success(let capture) = result {
                        capture.token.discard()
                    }
                    return
                }
                switch result {
                case .success(let capture):
                    if case .voiceEdit = captureIntent, releasedBeforeStart {
                        capture.token.discard()
                        self.showEditStartError(
                            "Sublime Text timed out")
                        return
                    }
                    let element = AXUIElementCreateApplication(
                        app.processIdentifier)
                    let selected = ScreenTextSelection(
                        text: capture.text,
                        element: element,
                        identity: .sublimeToken(capture.token),
                        isEditable: true)
                    switch captureIntent {
                    case .voiceEdit(let locked):
                        self.startCapturedEdit(
                            selected,
                            app: app,
                            locked: locked)
                    case .proofread:
                        self.startCapturedProofread(selected, app: app)
                    case .streamTyping:
                        selected.discardMutableIdentity()
                    }
                case .failure(.emptySelection):
                    self.showSelectionStartError(
                        captureKind == .proofread
                            ? "Select some text first, then proofread"
                            : "Select some text first, then speak an edit",
                        kind: captureKind)
                case .failure(.multipleSelections):
                    self.showSelectionStartError(
                        "Select one text range, then retry",
                        kind: captureKind)
                case .failure(.selectionTooLong):
                    self.showSelectionStartError(
                        "Select a shorter text range, then retry",
                        kind: captureKind)
                case .failure(.unsupportedView):
                    self.showSelectionStartError(
                        "Select text in a Sublime document, not Find or Console",
                        kind: captureKind)
                case .failure(.integrationNeedsRestart):
                    self.showSelectionStartError(
                        "Restart Sublime Text once, then retry",
                        kind: captureKind)
                case .failure(.integrationUnavailable):
                    if (captureKind == .proofread || !releasedBeforeStart),
                       let selected = ScreenContext.selectedText(of: app) {
                        switch captureIntent {
                        case .voiceEdit(let locked):
                            self.startCapturedEdit(
                                selected,
                                app: app,
                                locked: locked)
                        case .proofread:
                            self.startCapturedProofread(
                                selected, app: app,
                                inputGeneration: inputGeneration)
                        case .streamTyping:
                            selected.discardMutableIdentity()
                        }
                    } else {
                        self.showSelectionStartError(
                            "Can't reach Sublime Text",
                            kind: captureKind)
                    }
                }
            }
        }
    }

    private func clearSublimeCapture() {
        sublimeCaptureID = nil
        sublimeCaptureIntent = nil
        sublimeCaptureReleasedBeforeStart = false
    }

    private func startCapturedEdit(
        _ selected: ScreenTextSelection,
        app: NSRunningApplication?,
        locked: Bool
    ) {
        guard selected.text.unicodeScalars.count <= Self.maximumEditScalars else {
            selected.discardMutableIdentity()
            showEditStartError("Selection too long to voice-edit")
            return
        }
        // "Raw" mode: the instruction transcript skips the writing model —
        // the words go to the edit prompt verbatim, no cleanup needed.
        guard startRecording(locked: locked, explicitMode: "Raw", hudLabel: "Edit") else {
            selected.discardMutableIdentity()
            installEditStartRetry()
            return
        }
        editSession = (
            session: sessionID, selection: selected,
            bundleID: app?.bundleIdentifier)
        NSLog("Velora: edit session started — %ld chars selected in %@",
              selected.text.count, app?.bundleIdentifier ?? "unknown")
    }

    /// `inputGeneration` is read before an Accessibility capture; nil for
    /// clipboard and Sublime captures, which carry their own guards.
    private func startCapturedProofread(
        _ selected: ScreenTextSelection,
        app: NSRunningApplication?,
        inputGeneration: UInt64? = nil
    ) {
        guard selected.text.unicodeScalars.count <= Self.maximumEditScalars else {
            selected.discardMutableIdentity()
            showProofreadStartError("Selection too long to proofread")
            return
        }
        sendEditCommand(
            selection: selected,
            bundleID: app?.bundleIdentifier,
            instruction: Self.proofreadInstruction,
            kind: .proofread,
            inputGeneration: inputGeneration)
    }

    /// The error capsule's Retry button must retry Safe Voice Edit, not start
    /// an unrelated normal dictation. A click is a toggle-style action, so it
    /// always starts locked even when the configured hotkey uses hold mode.
    private func showEditStartError(_ message: String) {
        showSelectionStartError(message, kind: .voiceEdit)
    }

    private func showProofreadStartError(_ message: String) {
        showSelectionStartError(message, kind: .proofread)
    }

    private func showSelectionStartError(
        _ message: String,
        kind: EditRequestKind
    ) {
        showError(message, retryIntent: kind.retryIntent)
    }

    private func installEditStartRetry() {
        errorRetryIntent = .voiceEdit
    }

    private func sendEditCommand(
        selection: ScreenTextSelection,
        bundleID: String?,
        instruction: String,
        kind: EditRequestKind,
        inputGeneration: UInt64? = nil
    ) {
        guard supervisor.isReady else {
            selection.discardMutableIdentity()
            phase = .idle
            showError(
                supervisor.loadingStatus ?? "Writing engine is starting…",
                retryIntent: kind.retryIntent)
            return
        }
        guard !instruction.isEmpty else {
            selection.discardMutableIdentity()
            phase = .idle
            showError(
                "No instruction heard",
                retryIntent: kind.retryIntent)
            return
        }
        let id = UUID().uuidString
        pendingEdit = (
            id: id, selection: selection,
            bundleID: bundleID, kind: kind,
            inputGeneration: inputGeneration)
        phase = .editing
        if kind == .proofread {
            hud.model.recordingStart = nil
            hud.model.levels.reset()
            let app = bundleID.flatMap {
                NSRunningApplication.runningApplications(
                    withBundleIdentifier: $0).first
            }
            hud.model.beginSession(context: HUDSessionContext(
                appIcon: app?.icon,
                modeName: "Proofread"))
            hud.transition(to: .transcribing)
        }
        editDeadline.start(id: id, now: now(), budget: Self.editTimeout)
        armEditWatchdog()
        supervisor.send([
            "cmd": "edit_text", "id": id,
            "text": selection.text, "instruction": instruction,
        ])
        NSLog("Velora: edit_text sent — %ld chars, instruction %ld words",
              selection.text.count,
              instruction.split(separator: " ").count)
    }

    // Loading -> inference each gets a fresh bound; a cold load never spends inference's budget.
    private func armEditWatchdog() {
        editTimer?.invalidate()
        guard let deadline = editDeadline.deadline, let id = editDeadline.id else { return }
        editTimer = Timer.scheduledTimer(
            withTimeInterval: max(0.001, deadline.timeIntervalSince(now())), repeats: false
        ) { [weak self] _ in
            guard let self, let pending = self.pendingEdit, pending.id == id else { return }
            pending.selection.discardMutableIdentity()
            self.pendingEdit = nil
            self.editDeadline.clear()
            self.editTimer = nil
            self.supervisor.send(["cmd": "edit_cancel", "id": id])
            if self.phase == .editing { self.phase = .idle }
            self.showError("Edit timed out", retryIntent: pending.kind.retryIntent)
        }
    }

    private func applyEdit(
        pending: (
            id: String, selection: ScreenTextSelection, bundleID: String?,
            kind: EditRequestKind, inputGeneration: UInt64?
        ),
        text: String, applied: Bool, ms: Int, reason: String?
    ) {
        if !applied, reason == "no_change" {
            pending.selection.discardMutableIdentity()
            showNotice(symbol: "checkmark.circle", message: "No changes needed")
            return
        }
        guard applied else {
            pending.selection.discardMutableIdentity()
            // A guarded edit returns the original text — nothing worth
            // staging (the document still has it); leave the clipboard alone.
            NSLog("Velora: edit not applied (reason=%@)", reason ?? "model declined")
            showNotice(symbol: "pencil.slash", message: "Couldn't apply that edit")
            return
        }
        guard text != pending.selection.text else {
            pending.selection.discardMutableIdentity()
            showNotice(symbol: "checkmark.circle", message: "No changes needed")
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pending.selection.discardMutableIdentity()
            showNotice(symbol: "pencil.slash", message: "Couldn't apply that edit")
            return
        }
        guard !secureInputActive() else {
            pending.selection.discardMutableIdentity()
            showNotice(
                symbol: "lock.fill",
                message: "Secure field. Edit not copied")
            return
        }
        if let token = pending.selection.sublimeToken {
            applySublimeEdit(
                pending: pending,
                token: token,
                text: text,
                ms: ms)
            return
        }
        // AX-based editors keep a clipboard recovery path. Sublime performs
        // the exact replacement inside its plugin and must never touch the
        // user's clipboard.
        inserter.copyToClipboard(text)
        if case .clipboardCapture(let generation) = pending.selection.identity {
            applyClipboardCapturedEdit(
                pending: pending, text: text, ms: ms, generation: generation)
            return
        }
        guard pending.selection.isEditable else {
            showEditCopied(pending, text: text, message: pending.kind.clipboardNotice)
            return
        }
        guard Permissions.accessibilityGranted, TextInserter.canPostEvents,
              !secureInputActive(),
              let bundleID = pending.bundleID,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
        else {
            showEditCopied(pending, text: text, message: pending.kind.clipboardNotice)
            return
        }
        // The selection must still be what we edited, in the SAME field — the
        // same string selected elsewhere in the same field/page (two
        // "Approved" occurrences, say) must not be overwritten. If the user
        // clicked away or typed, replacing whatever is now selected would
        // corrupt their document. Recovery stays one step: the text is on the
        // clipboard. Voice Edit carries no input generation, so only an exact
        // AX range passes for it; Proofread also passes an untouched field.
        let verdict = { () -> SelectionReplaceVerdict in
            let latestApp = NSWorkspace.shared.frontmostApplication
            guard latestApp?.bundleIdentifier == bundleID else { return .focusMoved }
            return pending.selection.replaceVerdict(
                current: ScreenContext.selectedText(of: latestApp),
                focusedElement: ScreenContext.focusedElement(of: latestApp),
                inputUnchanged: pending.inputGeneration
                    == UserInputActivity.selectionSnapshot())
        }
        let initialVerdict = verdict()
        guard initialVerdict.allowsPaste else {
            veloraLog("Velora: edit paste skipped — \(initialVerdict)")
            showEditCopied(pending, text: text, message: "Selection changed. Edit copied")
            return
        }
        guard inserter.insertViaPasteboard(
            text,
            targetBundleID: bundleID,
            targetElement: pending.selection.element,
            additionalDeliveryCheck: { verdict().allowsPaste })
        else {
            veloraLog("Velora: edit paste refused by delivery guard — result left on clipboard")
            showEditCopied(pending, text: text, message: pending.kind.clipboardNotice)
            return
        }
        veloraLog("Velora: edit pasted — \(initialVerdict)")
        finishAppliedEdit(
            bundleID: bundleID, ms: ms, kind: pending.kind,
            original: pending.selection.text, edited: text)
    }

    /// Pastes over a clipboard-captured selection. No AX range exists to
    /// verify, so the guard is the frontmost app plus the physical-input
    /// generation: any press or click since the baseline means the selection
    /// may have moved. The baseline is the capture for proofread and the
    /// recording stop for voice edit, whose stop chord is itself input.
    /// Clicks made while the edit recording runs are not caught.
    private func applyClipboardCapturedEdit(
        pending: (
            id: String, selection: ScreenTextSelection, bundleID: String?,
            kind: EditRequestKind, inputGeneration: UInt64?
        ),
        text: String,
        ms: Int,
        generation: UInt64
    ) {
        guard let bundleID = pending.bundleID else {
            showEditCopied(pending, text: text, message: pending.kind.clipboardNotice)
            return
        }
        let baseline: UInt64? = pending.kind == .proofread
            ? generation : editStopGeneration
        let stillOwned = {
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
            else { return false }
            return baseline == UserInputActivity.selectionSnapshot()
        }
        guard stillOwned() else {
            veloraLog(
                "Velora: edit paste skipped — selection changed (front="
                    + (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")
                    + " baseline=\(baseline.map(String.init) ?? "none")"
                    + " now=\(UserInputActivity.selectionSnapshot()))")
            showEditCopied(pending, text: text, message: "Selection changed. Edit copied")
            return
        }
        guard inserter.insertViaPasteboard(
            text,
            targetBundleID: bundleID,
            additionalDeliveryCheck: stillOwned)
        else {
            veloraLog("Velora: edit paste refused by delivery guard — result left on clipboard")
            showEditCopied(pending, text: text, message: pending.kind.clipboardNotice)
            return
        }
        finishAppliedEdit(
            bundleID: bundleID, ms: ms, kind: pending.kind,
            original: pending.selection.text, edited: text)
    }

    private func applySublimeEdit(
        pending: (
            id: String, selection: ScreenTextSelection, bundleID: String?,
            kind: EditRequestKind, inputGeneration: UInt64?
        ),
        token: SublimeTextSelectionToken,
        text: String,
        ms: Int
    ) {
        guard !secureInputActive(),
              let bundleID = pending.bundleID,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
        else {
            token.discard()
            NSLog("Velora: Sublime edit skipped — target/selection/input changed")
            showNotice(
                symbol: "pencil.slash",
                message: "Selection changed. Try again")
            return
        }
        let applyID = UUID()
        sublimeApplyID = applyID
        sublimeApplyingToken = token
        sublimeQueue.async { [weak self] in
            // The client rechecks the exact frontmost Sublime PID, and Sublime
            // validates the view, selection, generation, and buffer revision
            // immediately before replacement.
            let result = token.replace(with: text)
            DispatchQueue.main.async {
                guard let self, self.sublimeApplyID == applyID else { return }
                self.sublimeApplyID = nil
                self.sublimeApplyingToken = nil
                switch result {
                case .applied:
                    self.finishAppliedEdit(
                        bundleID: bundleID, ms: ms, kind: pending.kind,
                        original: pending.selection.text, edited: text)
                case .rejected:
                    NSLog("Velora: Sublime edit skipped — plugin validation failed")
                    self.showNotice(
                        symbol: "pencil.slash",
                        message: "Selection changed. Try again")
                case .unknown:
                    NSLog("Velora: Sublime edit result could not be confirmed")
                    self.showNotice(
                        symbol: "exclamationmark.triangle.fill",
                        message: "Couldn't confirm whether Sublime applied the edit")
                }
            }
        }
    }

    private func cancelSublimeApply() {
        sublimeApplyID = nil
        sublimeApplyingToken?.discard()
        sublimeApplyingToken = nil
    }

    private func finishAppliedEdit(
        bundleID: String,
        ms: Int,
        kind: EditRequestKind,
        original: String,
        edited: String
    ) {
        // The edit rewrote text in place; the remembered delivery tail no
        // longer describes what sits before the caret.
        inserter.resetContinuationContext()
        lastInsertion = (bundleID: bundleID, at: Date())
        sounds.play(.stop)
        NSLog("Velora: edit applied (%d ms)", ms)
        let notice = kind.successNotice
        showEditOutcome(
            kind: kind, original: original, edited: edited,
            symbol: notice.symbol, message: notice.message)
    }

    /// The edit result stayed on the clipboard instead of replacing the
    /// selection.
    private func showEditCopied(
        _ pending: (
            id: String, selection: ScreenTextSelection, bundleID: String?,
            kind: EditRequestKind, inputGeneration: UInt64?
        ),
        text: String,
        message: String
    ) {
        showEditOutcome(
            kind: pending.kind, original: pending.selection.text, edited: text,
            symbol: "doc.on.clipboard", message: message)
    }

    /// Proofread shows what it changed under the outcome line, so a fix is
    /// visible whether it was pasted or left on the clipboard. Voice Edit
    /// keeps its one-line notice.
    private func showEditOutcome(
        kind: EditRequestKind,
        original: String,
        edited: String,
        symbol: String,
        message: String
    ) {
        let segments = kind == .proofread
            ? TextDiff.words(from: original, to: edited).excerpt()
            : []
        guard !segments.isEmpty else {
            showNotice(symbol: symbol, message: message)
            return
        }
        actionResultTarget = nil
        let state = HUDState.diff(symbol: symbol, message: message, segments: segments)
        hud.transition(to: state)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.diffDisplaySeconds) { [weak self] in
            // Only hide OUR diff: a later toast keeps its own timer.
            guard let self, self.hud.model.state == state else { return }
            self.hud.transition(to: .hidden(.success))
            self.flushDeferredLearnedToastIfPossible()
        }
    }

    /// Pastes the last dictation's ORIGINAL raw transcript — exactly what the
    /// speech model heard, before any cleanup. The escape hatch for a cleanup
    /// that changed meaning: no engine round-trip, no STT re-run, works even
    /// after the audio clip has been pruned.
    func pasteLastRawOriginal() {
        guard let record = history.recent(limit: 1).first else {
            showError("No recent dictation")
            return
        }
        let raw = record.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            showError("The last dictation has no transcript")
            return
        }
        inserter.copyToClipboard(raw)
        showNotice(symbol: "doc.on.clipboard.fill", message: "Original words copied")

    }

    /// Pastes a completed "Reformat Last as…" result back into its origin app.
    private func applyReformat(
        id: Int64, raw: String, text: String, mode: String?,
        sttMs: Int, cleanupMs: Int, cleanupApplied: Bool, cleanupWallMs: Int?
    ) {
        guard let pending = pendingReformat, pending.id == id else { return }
        pendingReformat = nil
        history.updateAfterReprocess(
            id: id, raw: raw, final: text, mode: mode,
            sttMs: sttMs, cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        inserter.copyToClipboard(text)
        if let bundleID = pending.bundleID,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate(options: [.activateAllWindows])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                // Same rails as a live insertion (review finding): never
                // synthesize input without the grant, into a secure field, or
                // into an app other than the reformat's origin. The text is
                // already on the clipboard for a manual paste either way.
                guard Permissions.accessibilityGranted, TextInserter.canPostEvents,
                      !secureInputActive(),
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
                else {
                    NSLog("Velora: reformat paste skipped — target not ready (text on clipboard)")
                    return
                }
                self.inserter.insert(text, targetBundleID: bundleID, mode: mode)
            }
        }
    }

    // MARK: - Learning loop (learn corrections from post-dictation edits)

    /// Remembers the focused field + exactly what we inserted, so a later edit
    /// can be diffed. Only for compose-box-sized insertions — we never learn
    /// from a big document (can't isolate our span and would freeze).
    private func captureLearningBaseline(text: String, bundleID: String?, session: String) {
        guard config.learnFromEdits else { return }
        let inserted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalizedTokens = CorrectionDiff.normalizedTokens(inserted),
              !normalizedTokens.isEmpty else {
            veloraLog(
                "Velora: learning — baseline skipped (empty or >\(Self.learningMaxTokens) tokens)")
            return
        }
        let insertedTokens = Set(normalizedTokens)
        // Let the ⌘V paste settle, then grab the focused element (main thread —
        // just a couple of timeout-capped AX calls).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            let app = bundleID.flatMap {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
            } ?? NSWorkspace.shared.frontmostApplication
            guard let element = ScreenContext.focusedElement(of: app) else {
                veloraLog("Velora: learning — no focused AX element (app=\(app?.bundleIdentifier ?? "nil")), cannot watch edits")
                return
            }
            // A completed next insertion supersedes the single retained
            // baseline. Give the prior field one final timer-style read first
            // so timer-only AX surfaces do not silently drop an edit.
            if self.pendingLearning != nil {
                self.evaluatePendingLearning(consume: true)
            }
            self.pendingLearning = (element, inserted, insertedTokens, session)
            self.scheduleLearningRecheck()
            // Real-time: watch the field itself; edits evaluate a debounce
            // after the last keystroke instead of waiting for the 60s timer.
            self.editWatcher.onChange = { [weak self] in self?.scheduleEditEvaluation() }
            let watching = self.editWatcher.watch(element)
            veloraLog("Velora: learning — baseline set (\(normalizedTokens.count) tokens, watch=\(watching ? "live" : "timer-only"))")
        }
    }

    /// Debounces watcher events: evaluate ~2s after the LAST value change.
    private func scheduleEditEvaluation() {
        guard pendingLearning != nil else { return }
        editDebounceTimer?.invalidate()
        editDebounceTimer = Timer.scheduledTimer(
            withTimeInterval: Self.editDebounce, repeats: false
        ) { [weak self] _ in
            self?.evaluatePendingLearning(consume: false)
        }
    }

    /// Clears the baseline and every trigger watching it (one consume, ever).
    private func consumePendingLearning() {
        pendingLearning = nil
        learningRecheckTimer?.invalidate()
        learningRecheckTimer = nil
        editDebounceTimer?.invalidate()
        editDebounceTimer = nil
        editWatcher.stop()
    }

    /// Arms the one-shot deferred re-check (~60 s after insert). Main thread,
    /// like the rest of this class; superseding a previous timer keeps at most
    /// one re-check pending — always for the newest baseline.
    private func scheduleLearningRecheck() {
        learningRecheckTimer?.invalidate()
        learningRecheckTimer = Timer.scheduledTimer(
            withTimeInterval: Self.learningRecheckDelay, repeats: false
        ) { [weak self] _ in
            self?.checkPendingLearning()
        }
    }

    /// Consume-now entry point for the 60-second fallback timer.
    private func checkPendingLearning() {
        evaluatePendingLearning(consume: true)
    }

    /// Diffs what we inserted against the (possibly-edited) field and learns any
    /// word-for-word corrections. The AX read + diff run OFF the main thread so a
    /// wedged app can't stall the hotkey; only the store update touches main.
    ///
    /// `consume: false` (real-time watcher path) keeps the baseline alive while
    /// the edit yields no corrections — the user may just be typing MORE text —
    /// and consumes it on the first actual observation (re-observing the same
    /// pair per keystroke would double-count toward the 2-sighting threshold).
    private func evaluatePendingLearning(consume: Bool) {
        guard config.learnFromEdits, let pending = pendingLearning else {
            if consume { consumePendingLearning() }
            return
        }
        if consume { consumePendingLearning() }
        contextQueue.async { [weak self] in
            guard let self else { return }
            guard let edited = ScreenContext.stringValue(of: pending.element) else {
                // Unobservable (field gone/unreadable) — never a quality verdict.
                veloraLog("Velora: learning — field unreadable at evaluate (consume=\(consume))")
                return
            }
            guard edited != pending.inserted else {
                // Untouched. Only the final (consuming) check is an honest
                // "unchanged" observation — a live watcher tick just means the
                // user hasn't edited YET.
                if consume {
                    self.history.markQualityObservation(
                        session: pending.session, state: .unchanged)
                }
                return
            }
            // Size cap only (a real document never diffs; would freeze/mislead).
            // Fields BIGGER than the insertion are fine below the cap:
            // CorrectionDiff isolates the best-matching window itself, so a
            // TextEdit/Notes doc accumulating several dictations still learns.
            guard CorrectionDiff.normalizedTokens(edited) != nil else {
                // Unsupported (oversized field) — no observation either way.
                veloraLog(
                    "Velora: learning — field too large to diff (>\(Self.learningMaxTokens) tokens)")
                return
            }

            let corrections = CorrectionDiff.corrections(baseline: pending.inserted, edited: edited)
                .filter {
                    CorrectionDiff.normalizedToken($0.wrong)
                        .map(pending.insertedTokens.contains) ?? false
                }
            guard !corrections.isEmpty else {
                // The field changed but nothing learnable was isolated. If our
                // inserted span survives verbatim inside the larger text, the
                // user only added around it — an honest "unchanged" at the
                // final check. Anything else (cleared on send, wholesale
                // rewrite) is ambiguous and stays unobserved.
                if consume, edited.contains(pending.inserted) {
                    self.history.markQualityObservation(
                        session: pending.session, state: .unchanged)
                }
                veloraLog("Velora: learning — edit seen, no learnable 1:1 correction (consume=\(consume))")
                return
            }
            DispatchQueue.main.async {
                if !consume {
                    // A later trigger may have consumed the baseline while we
                    // were reading — never observe the same edit twice. Match
                    // by IDENTITY (the inserted text), not mere presence: a new
                    // dictation may have installed a fresh baseline meanwhile,
                    // and consuming THAT would kill its watcher (review
                    // finding).
                    guard self.pendingLearning?.inserted == pending.inserted,
                          self.pendingLearning?.session == pending.session else { return }
                    self.consumePendingLearning()
                }
                // A demonstrable user edit of our inserted words — the one
                // honest "edited" signal (regardless of whether the dictionary
                // commits the correction pair).
                self.history.markQualityObservation(
                    session: pending.session, state: .edited)
                let committed = self.dictionary.observeCorrections(
                    corrections.map { ($0.wrong, $0.right) })
                veloraLog("Velora: learning — \(corrections.count) correction(s) observed, \(committed.count) committed")
                if let first = committed.first {
                    self.showLearnedToast(first)
                }
            }
        }
    }

    /// Wispr-style feedback: the pill returns briefly with the mishearing
    /// struck through and the fix next to it. Only when nothing else is using
    /// the HUD — a toast must never stomp an active dictation.
    private func showLearnedToast(_ pair: (wrong: String, right: String)) {
        guard phase == .idle, hud.model.state.isAvailable else {
            deferredLearnedToast = pair
            return
        }
        presentLearnedToast(pair)
    }

    private func flushDeferredLearnedToastIfPossible() {
        guard let pair = deferredLearnedToast,
              phase == .idle, hud.model.state.isAvailable else { return }
        deferredLearnedToast = nil
        presentLearnedToast(pair)
    }

    /// The HUD is shared with file transcription and meeting capture. Their
    /// notices can finish while dictation is already idle, so phase changes
    /// alone cannot release deferred learned feedback.
    func hudDidBecomeAvailable() {
        flushDeferredLearnedToastIfPossible()
    }

    private func presentLearnedToast(_ pair: (wrong: String, right: String)) {
        hud.transition(to: .learned(wrong: pair.wrong, right: pair.right))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            guard let self, case .learned = self.hud.model.state else { return }
            self.hud.transition(to: .hidden(.success))
            self.flushDeferredLearnedToastIfPossible()
        }
    }

    // MARK: - Error retry

    private func retryFromError() {
        hud.transition(to: .hidden(.cancel))
        phase = .idle
        // Retry may immediately start another session. Wait until that decision
        // has settled; the flush keeps the toast deferred if the HUD is busy.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.flushDeferredLearnedToastIfPossible()
        }
        if let action = errorRetryAction {
            errorRetryAction = nil
            errorRetryIntent = .dictation
            hud.model.retryTitle = "Retry"
            action()
            return
        }
        let intent = errorRetryIntent
        errorRetryIntent = .dictation
        intent.perform(
            dictation: {
                // Retry the start as asked: a Home take stays clipboard-only,
                // even one a guard refused before it began.
                let delivery = retryDelivery
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.startRecording(locked: true, delivery: delivery)
                }
            },
            voiceEdit: { [weak self] in
                self?.beginEditSession(locked: true)
            },
            proofread: { [weak self] in
                self?.beginProofreadSession()
            })
    }

    // MARK: - Recording lifecycle

    @discardableResult
    func startRecording(
        locked: Bool, explicitMode: String? = nil, external: Bool = false,
        hudLabel: String? = nil, streamTyping: Bool = false,
        livePreview: Bool = false,
        autoSend: Bool = false,
        targetAppOverride: NSRunningApplication? = nil,
        contextPolicy: RecordingContextPolicy = .ordinary,
        delivery: DictationIntent.Delivery = .frontApp,
        modeOverride: String? = nil
    ) -> Bool {
        guard !terminating, phase == .idle else { return false }
        let ordinaryTake = !external && !streamTyping && hudLabel == nil && explicitMode == nil
        let delivery = ordinaryTake && config.dictationDelivery == .copyOnly ? .clipboardOnly : delivery
        if graceSessionID != nil || cancelGraceSessionID != nil {
            showNotice(symbol: "hourglass", message: "Finishing dictation…")
            return false
        }
        guard pendingEdit == nil else {
            showNotice(symbol: "hourglass", message: "Current edit is still finishing")
            return false
        }
        guard streamCancellation == nil else {
            NSLog("Velora: recording deferred — restoring a cancelled stream draft")
            return false
        }
        // Action execution drives focus and may synthesize text while the
        // controller phase is idle. Starting any dictation in that interval
        // would allow two independent keyboard-event streams to interleave.
        guard actionsStorage?.isRunning != true else {
            NSLog("Velora: recording refused — an action is still running")
            return false
        }

        // Recorded before the refusals below, whose error pill offers Retry.
        // A press refused above shows no Retry and leaves it alone: a live
        // take or an earlier error keeps its own.
        retryDelivery = delivery

        if let reason = recordingBlockReason?() {
            showError(reason)
            return false
        }

        // A fresh press supersedes any lingering error/fallback HUD: clear its
        // one-shot retry action so we start clean (the transition to
        // `.listening` below replaces the error visual).
        errorRetryAction = nil
        errorRetryIntent = .dictation
        hud.model.retryTitle = "Retry"

        // Secure input (password fields): refuse with an error HUD.
        guard !secureInputActive() else {
            NSLog("Velora: recording refused — secure input active")
            showError("Secure field. Can't dictate")
            return false
        }
        guard micAuthorized() else {
            NSLog("Velora: recording refused — microphone authorization missing")
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            showError("Microphone access needed")
            return false
        }
        guard supervisor.isReady else {
            NSLog("Velora: recording refused — engine not ready")
            // First run: say WHAT is happening ("Downloading the speech model
            // (1.6 GB) — 42%") instead of a vague "starting…".
            showError(supervisor.loadingStatus ?? "Speech engine is starting…")
            return false
        }

        // Decide once, before opening the microphone, what this take does to
        // whatever else is playing. One lever, chosen by a table: a headset
        // that is also the microphone is lowered and never paused, a browser or
        // a call is never touched, and one dedicated player is paused only
        // after the coordinator verifies the pause.
        playback.apply(playbackPlan())

        // A new take owns the pill: the strip, the rule offer and the Retry
        // window belong to the one before it.
        dismissModeSurfaces()
        let pickedBeforeStart = modeSwitch.pendingPick
        modeSwitch.pendingPick = nil

        sessionID = UUID().uuidString
        stopTiming = nil
        protectedLateFinalSessionID = nil
        stopEnqueuedSession = nil
        rawTranscript = nil
        sttMs = nil
        failedWindowCount = 0
        failedWindowS = 0
        recordingStart = nil
        recordingDurationMs = nil
        activeTranscribeTimeout = Self.minimumTranscribeTimeout
        transcribeSleeping = false
        lastSTTProgressPercent = 0
        autoStopLimitSeconds = nil
        recordingLimitStoppedSessionID = nil
        recordingLimitTimer?.invalidate()
        recordingLimitTimer = nil
        pendingTakeEndNotice = nil
        microphoneLostSessionID = nil
        recordingLimitNoticeScheduled = false
        stopAfterCaptureStarts = false
        captureStartTimer?.invalidate()
        captureStartTimer = nil
        timeoutErrorAt = nil  // a stale timeout must never drop THIS session's final
        graceTimer?.invalidate()
        graceTimer = nil
        graceSessionID = nil

        // Context chip: the target app's actual icon + the client-side
        // detected mode label (ModeCategory mirrors the engine's map).
        let liveApp = NSWorkspace.shared.frontmostApplication
        let liveAppIsExternal = liveApp?.processIdentifier
            != ProcessInfo.processInfo.processIdentifier
        let liveExternalApp = liveAppIsExternal ? liveApp : nil
        sessionIntent = DictationIntent(delivery: delivery, startedInVelora: !liveAppIsExternal)
        sessionDeliveryPreference = ordinaryTake ? config.dictationDelivery : .pasteAndKeep
        sessionShowsLiveWords = ordinaryTake && (config.showLiveWords || autoSend)
        autoSendSession = autoSend ? sessionID : nil
        ordinaryDictationSession = ordinaryTake ? sessionID : nil
        sentSegmentCountInTake = 0
        let targetApp = external
            ? nil
            : sessionIntent.targetApp(
                override: targetAppOverride, liveExternal: liveExternalApp,
                tracked: contextTracker.frontmost)

        // The heavy screen read runs once in the background, but `start` still
        // carries the cheap focused-window title/URL entities: the engine biases
        // Whisper toward the names on screen before a word is spoken, resolves a
        // browser session to its site mode while Stream Typing is live, and the
        // HUD chip needs the site to say "Chat" instead of "Browser".
        var enriched = external
            ? AppContext(bundleID: nil, appName: "Local agent")
            : AppContext(
                bundleID: targetApp?.bundleIdentifier,
                appName: targetApp?.localizedName)
        var pageURL: URL?
        if !external {
            enriched.entities = Self.recordingEntities(policy: contextPolicy) {
                let read = ScreenContext.entitiesAndURL(
                    for: targetApp,
                    category: ModeCategory.category(
                        forBundleID: enriched.bundleID))
                pageURL = read.url
                return read.entities
            }
        }
        sessionContext = enriched
        let modeStart = beginModeSwitching(
            ordinary: ordinaryTake, bundleID: enriched.bundleID, entities: enriched.entities,
            pageURL: pageURL, targetApp: targetApp,
            pick: modeOverride ?? pickedBeforeStart)
        if !enriched.entities.isEmpty {
            // Log only types/count — never the values (subject lines, names,
            // page titles are private and would persist in the unified log).
            NSLog("Velora: screen context — %ld entities [%@]",
                  enriched.entities.count,
                  enriched.entities.map { $0.type }.joined(separator: ", "))
        }
        let autoSendGuarded = autoSend && AutoSendPolicy.isBlocked(
            bundleID: enriched.bundleID,
            blockedApps: config.autoSendBlockedApps)
        let inRecordingSendLabel: String? = {
            guard ordinaryTake, !autoSend,
                  sessionIntent.delivery == .frontApp,
                  sessionDeliveryPreference != .copyOnly,
                  let sendKey = config.activeSendWhileRecordingHotkey,
                  !AutoSendPolicy.isBlocked(
                      bundleID: enriched.bundleID,
                      blockedApps: config.autoSendBlockedApps)
            else { return nil }
            return sendKey.displayLabel
        }()
        hud.model.beginSession(context: HUDSessionContext(
            appIcon: targetApp?.icon,
            appID: enriched.bundleID,
            modeName: hudLabel ?? explicitMode
                ?? modeStart.chipName
                ?? ModeApplicationIndex.shared.modeName(forBundleID: sessionContext?.bundleID)
                ?? ModeCategory.displayName(
                    forBundleID: sessionContext?.bundleID,
                    // Detected web app (Gmail, Notion…): the chip mirrors the
                    // engine's site→mode refinement instead of saying "Browser".
                    siteSlug: enriched.entities.first { $0.type == "site" }?.value),
            siteName: hudLabel == nil && explicitMode == nil ? modeStart.siteName : nil,
            livePreview: livePreview || sessionShowsLiveWords,
            autoSend: autoSend,
            autoSendGuarded: autoSendGuarded,
            sendShortcutLabel: inRecordingSendLabel,
            switchable: ordinaryTake))
        hud.model.contextBadges = modeStart.badges

        NSLog(
            "Velora: engine start session=%@ target=%@",
            sessionID, sessionContext?.bundleID ?? "unknown")
        var startCommand: [String: Any] = [
            "cmd": "start",
            "session": sessionID,
            "context": sessionContext?.payload ?? [:],
        ]
        if let explicitMode {
            var payload = startCommand["context"] as? [String: Any] ?? [:]
            payload["mode"] = explicitMode
            startCommand["context"] = payload
        }
        if !modeStart.payload.isEmpty || modeSwitch.override != nil {
            var payload = startCommand["context"] as? [String: Any] ?? [:]
            for (key, value) in modeStart.payload { payload[key] = value }
            // A pick made before the take (the idle pill, a mode's shortcut)
            // is explicit from the first chunk, so streaming cleanup runs in it.
            if let pick = modeSwitch.override { payload["mode"] = pick }
            startCommand["context"] = payload
        }
        if ordinaryTake, let route = KeyboardLanguageRouting.context(config: config) {
            var payload = startCommand["context"] as? [String: Any] ?? [:]
            payload["keyboard_route"] = route
            startCommand["context"] = payload
        }
        if sessionShowsLiveWords {
            var payload = startCommand["context"] as? [String: Any] ?? [:]
            payload["preview_only"] = true
            startCommand["context"] = payload
        }
        if streamTyping {
            var payload = startCommand["context"] as? [String: Any] ?? [:]
            payload["stream_typing"] = true
            startCommand["context"] = payload
        }
        phase = .starting(locked: locked)
        supervisor.send(startCommand)

        // Keep ready window identity; Context retries a newly activated app's
        // missing window off this path. External listening and Actions stay excluded.
        glossarySession.cancel()
        if !external, Self.gathersRichRecordingEntities(policy: contextPolicy) {
            glossarySession.start(ScreenContext.glossaryReader(
                for: targetApp,
                category: ModeCategory.category(forBundleID: enriched.bundleID)))
        }

        // No HUD transition while capture spins up: a hidden HUD stays hidden
        // and the standby pill morphs straight to `.listening` on success —
        // flashing the wide "Starting microphone…" capsule on every start read
        // as jank. The 8 s watchdog below still surfaces a mic that never
        // starts, and a capture failure shows the error HUD immediately.
        let client = supervisor.client
        let requestedSession = sessionID
        let recordingLimit = recordingLimit()
        takeLevelSession = requestedSession
        deadInputRescueAttempted = false
        capture.onExactZeroRun = { [weak self] seconds in
            self?.rescueDeadInput(seconds: seconds)
        }
        capture.start(
            onChunk: { data in client.send(audio: data) },
            onLevel: { [weak self] bands in self?.hud.model.levels.push(bands) },
            maxRecordingSeconds: recordingLimit,
            onLimit: { [weak self] in
                self?.stopAtRecordingLimit(
                    session: requestedSession, seconds: recordingLimit)
            },
            // Asked when the device is lost, not now: the take's kind is
            // recorded after this call returns. Only a take whose captured
            // words would be kept anyway may go on recording from another
            // microphone; an instruction with a hole in it is cancelled.
            recoversLostInput: { [weak self] in
                self?.microphoneLossOutcome() == .transcribeCaptured
            }
        ) { [weak self] result in
            guard let self, self.sessionID == requestedSession,
                  case .starting(let currentLocked) = self.phase else { return }
            self.captureStartTimer?.invalidate()
            self.captureStartTimer = nil
            switch result {
            case .failure(let error):
                self.supervisor.send(["cmd": "cancel", "session": requestedSession])
                self.showError(error.localizedDescription)
            case .success:
                self.recordingStart = Date()
                // Shared Bluetooth headsets defer ducking until the mic has
                // opened and switched into HFP so the profile switch does not
                // jump volume back up.
                self.playback.applyDeferredAfterCaptureStart()
                self.hud.model.levels.reset()
                self.hud.model.recordingStart = self.recordingStart
                self.hud.model.activeInputBadge = BluetoothBadgeLabel.label(
                    for: self.capture.currentDevice,
                    stereoHFPActive: BluetoothStereoHFPController.shared.isStereoHFPActive)
                self.hud.transition(to: .listening)
                self.sounds.play(.start)
                self.phase = .recording(locked: currentLocked)
                // A wall-clock stop covers pauses or dropped input buffers;
                // AudioCapture separately caps the PCM sent to the socket.
                self.recordingLimitTimer = Timer.scheduledTimer(
                    withTimeInterval: recordingLimit, repeats: false
                ) { [weak self] _ in
                    self?.stopAtRecordingLimit(
                        session: requestedSession, seconds: recordingLimit)
                }
                if self.stopAfterCaptureStarts {
                    self.stopAfterCaptureStarts = false
                    self.stopAndTranscribe()
                }
            }
        }
        captureStartTimer = Timer.scheduledTimer(
            withTimeInterval: 8, repeats: false
        ) { [weak self] _ in
            guard let self, self.sessionID == requestedSession,
                  case .starting = self.phase else { return }
            self.supervisor.send(["cmd": "cancel", "session": requestedSession])
            self.cancelledSessionID = requestedSession
            self.showError("Microphone didn't start")
        }
        return true
    }

    private func stopAtRecordingLimit(session: String, seconds: Double) {
        guard sessionID == session else { return }
        // The sample cap may fire before the first PCM readiness callback
        // changes phase; finish as soon as capture reports it has started.
        if case .starting = phase {
            recordingLimitStoppedSessionID = session
            autoStopLimitSeconds = seconds
            stopAfterCaptureStarts = true
            return
        }
        guard isRecording else { return }
        recordingLimitStoppedSessionID = session
        autoStopLimitSeconds = seconds
        stopAndTranscribe()
    }

    private func stopAndTranscribe() {
        guard isRecording else { return }
        stopTiming = (sessionID, ProcessInfo.processInfo.systemUptime)
        logStopStage(.requested, session: sessionID)
        recordingLimitTimer?.invalidate()
        recordingLimitTimer = nil

        if editSession != nil {
            editStopGeneration = UserInputActivity.selectionSnapshot()
        }
        recordingDurationMs = elapsedRecordingMs
        // The release cue answers now. `stop` stays on the paths that act on
        // an existing result (an applied edit, a finished meeting), so the two
        // cues never fire for the same event.
        sounds.play(.preStop)
        // Take completed spelling data exactly once; finalization never waits.
        var stopCmd: [String: Any] = ["cmd": "stop", "session": sessionID]
        let glossary = glossarySession.take()
        if !glossary.isEmpty {
            stopCmd["entities"] = glossary.map { $0.payload }
        }
        // A take whose mode was named or switched ends in the mode on its
        // chip: the engine cleans the whole take in it, including a switch
        // back to the app's own mode. Only this dictation.
        if let mode = modeSwitch.stopMode {
            stopCmd["mode"] = mode
        }
        let stoppedSession = sessionID
        lockModeChip()
        hud.transition(to: .transcribing)
        phase = .transcribing
        capture.stop { [weak self] in
            guard let self else { return }
            self.logStopStage(.captureDrained, session: stoppedSession)
            // Unconditional: each restore is a no-op when it owes nothing,
              // so toggling the setting mid-recording can't wedge the volume.
            self.playback.restore()
            guard self.sessionID == stoppedSession,
                  self.phase == .transcribing,
                  self.cancelledSessionID != stoppedSession else { return }
            NSLog("Velora: engine stop session=%@", stoppedSession)
            self.sendStopIfNeeded(session: stoppedSession, command: stopCmd)
            if self.terminationSession == stoppedSession {
                self.armTerminationTimer()
            }
        }
    }

    private func sendStopIfNeeded(session: String, command: [String: Any]) {
        // Engine auto-stop may win the race with capture's stop callback.
        // Preserve a newer engine-announced bound instead of re-arming here.
        guard stopEnqueuedSession != session else { return }
        supervisor.send(command)
        logStopStage(.stopEnqueued, session: session)
        stopEnqueuedSession = session
        armTranscribeTimeout()
    }

    // All stages share the same clock; no wall-clock adjustment affects the receipt.
    private func logStopStage(_ stage: StopStage, session: String) {
        guard let timing = stopTiming, timing.session == session else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = Int(max(0, uptime - timing.uptime) * 1_000)
        veloraLog("Velora: stop-path session=\(session) stage=\(stage.rawValue) elapsed_ms=\(elapsed) uptime_ms=\(Int(uptime * 1_000))")
    }

    /// (Re)arms the stop→final watchdog from each engine step bound. The
    /// initial timer uses main's duration floor until the first event arrives.
    /// A final racing expiry keeps main's late-final grace; Esc remains final.
    private func armTranscribeTimeout(after explicitTimeout: TimeInterval? = nil) {
        activeTranscribeTimeout = max(
            Self.minimumTranscribeTimeout,
            explicitTimeout ?? Self.minimumTranscribeTimeout)
        transcribeStartedAt = now()
        transcribeTimer?.invalidate()
        if transcribeSleeping {
            transcribeTimer = nil
            return
        }
        transcribeTimer = Timer.scheduledTimer(
            withTimeInterval: activeTranscribeTimeout, repeats: false
        ) { [weak self] _ in
            self?.finishStalledTranscribe()
        }
    }

    private func suspendTranscribeWatchdog() {
        guard phase == .transcribing else { return }
        transcribeSleeping = true
        transcribeTimer?.invalidate()
        transcribeTimer = nil
    }

    private func resumeTranscribeWatchdog() {
        guard transcribeSleeping else { return }
        transcribeSleeping = false
        if phase == .transcribing {
            armTranscribeTimeout(after: activeTranscribeTimeout)
        }
    }

    private func finishStalledTranscribe() {
        guard phase == .transcribing else { return }
        let stalledSession = sessionID
        transcribeTimer?.invalidate()
        transcribeTimer = nil
        timeoutErrorAt = now()
        graceSessionID = stalledSession
        let generation = supervisor.processGeneration
        graceTimer?.invalidate()
        // The old engine owns its spool through the grace. A late final may
        // still insert; replacement afterwards is immediate, without crash backoff.
        graceTimer = scheduleGrace(Self.lateFinalGrace) { [weak self] in
            guard let self, self.graceSessionID == stalledSession,
                  self.supervisor.processGeneration == generation else { return }
            self.graceSessionID = nil
            self.graceTimer = nil
            self.cancelledSessionID = stalledSession
            self.countRecoveryRestart()
            self.supervisor.restartForStall()
        }
        showError("Transcription timed out")
    }

    private func countRecoveryRestart() {
        // A process restart consumes one attempt for every pending recovery row.
        for id in interruptedRows.keys {
            recoveryStallRestarts[id, default: 0] += 1
        }
    }

    /// A hotkey can detect the same expired step if its timer callback has
    /// not run. Sleep never counts toward the elapsed step time.
    @discardableResult
    private func resetIfStuckTranscribing() -> Bool {
        guard phase == .transcribing, !transcribeSleeping else { return false }
        let elapsed = transcribeStartedAt.map { now().timeIntervalSince($0) } ?? 0
        guard elapsed >= activeTranscribeTimeout else { return false }
        NSLog("Velora: hotkey found stalled transcription after %.1fs", elapsed)
        finishStalledTranscribe()
        return true
    }

    /// Esc or explicit cancel: stop everything, insert nothing.
    func cancel() {
        // Invalidate late screen reads even when another operation owns Escape.
        glossarySession.cancel()
        if let pending = pendingEdit {
            pending.selection.discardMutableIdentity()
            supervisor.send(["cmd": "edit_cancel", "id": pending.id])
            pendingEdit = nil
            editTimer?.invalidate()
            editTimer = nil
            editDeadline.clear()
            if phase == .editing { phase = .idle }
            hud.transition(to: .hidden(.cancel))
            return
        }
        if phase == .idle, sublimeCaptureID != nil {
            clearSublimeCapture()
            hud.transition(to: .hidden(.cancel))
            return
        }
        if phase == .idle, sublimeApplyID != nil {
            cancelSublimeApply()
            hud.transition(to: .hidden(.cancel))
            return
        }
        if phase == .idle, let stalled = graceSessionID {
            // Escape during the late-final grace still means discard. Clear
            // insertion eligibility before asking the engine to delete audio.
            graceTimer?.invalidate()
            graceTimer = nil
            graceSessionID = nil
            timeoutErrorAt = nil
            cancelledSessionID = stalled
            supervisor.send(["cmd": "cancel", "session": stalled])
            armCancelGrace(for: stalled)
            hud.transition(to: .hidden(.cancel))
            return
        }
        guard phase != .idle else { return }
        let awaitingFinal = phase == .transcribing
        captureStartTimer?.invalidate()
        captureStartTimer = nil
        transcribeTimer?.invalidate()
        transcribeTimer = nil

        // Mark this session cancelled so a late `final` for it is refused
        // (the user explicitly gave up on it).
        cancelledSessionID = sessionID
        autoSendSession = nil
        sentSegmentCountInTake = 0
        hud.model.inRecordingSendPendingCount = inFlightSendSegments.count
        hud.model.clearInRecordingSendFlash()
        cancelStreamDraft()
        stopAfterCaptureStarts = false
        editSession?.selection.discardMutableIdentity()
        editSession = nil
        if let pending = pendingEdit {
            pending.selection.discardMutableIdentity()
            supervisor.send(["cmd": "edit_cancel", "id": pending.id])
            pendingEdit = nil
        }
        editTimer?.invalidate()
        editTimer = nil
        editDeadline.clear()
        stopCaptureAndRestoreMedia()
        NSLog("Velora: engine cancel session=%@", sessionID)
        supervisor.send(["cmd": "cancel", "session": sessionID])
        if awaitingFinal {
            armCancelGrace(for: sessionID)
        }
        hud.model.recordingStart = nil
        phase = .idle
        hud.transition(to: .hidden(.cancel))
        failExternalRequest(for: sessionID, error: .cancelled)
    }

    private func armCancelGrace(for session: String) {
        cancelGraceSessionID = session
        let generation = supervisor.processGeneration
        cancelGraceTimer?.invalidate()
        // Acknowledgement arrives only after finalization ends. Replace an
        // executor that cannot confirm Esc within the same bounded grace.
        cancelGraceTimer = scheduleGrace(Self.lateFinalGrace) { [weak self] in
            guard let self, self.cancelGraceSessionID == session,
                  self.supervisor.processGeneration == generation else { return }
            self.cancelGraceSessionID = nil
            self.cancelGraceTimer = nil
            self.supervisor.restartForStall()
        }
    }

    private func showError(
        _ message: String, retryIntent explicitRetryIntent: ErrorRetryIntent? = nil,
        cue: SoundPlayer.Cue = .error
    ) {
        // Context has no recovery/history lifetime after a recording failure.
        glossarySession.cancel()
        clearSublimeCapture()
        cancelStreamDraft()
        let failedSession = sessionID
        let retryIntent = ErrorRetryIntent.resolve(
            explicit: explicitRetryIntent,
            failedSession: failedSession,
            editInstructionSession: editSession?.session)
        if LateFinalPolicy.errorCancelsSession(
            failedSession,
            editInstructionSession: editSession?.session,
            externalRequestSession: externalRequest?.session,
            actionInstructionSession: actionSession
        ) {
            // Once the requester has received a failure, a late final must not
            // fall through into the normal paste path. The same rule is
            // critical for Voice Edit: its transcript is an instruction, so
            // after an edit timeout/error it must never become normal dictated
            // text merely because showError clears the captured selection.
            cancelledSessionID = failedSession
        }
        if actionSession == failedSession {
            actionSession = nil
        }
        if autoSendSession == failedSession {
            autoSendSession = nil
        }
        if editSession?.session == failedSession {
            editSession?.selection.discardMutableIdentity()
            editSession = nil
        }
        // Deliberately does NOT clear pendingEdit: showError is a catch-all
        // reached by unrelated failures (e.g. a rejected "Reformat Last as…"
        // while an edit is in flight), and discarding a valid edit round-trip
        // here would lose its result. The edit owns its own lifecycle —
        // editTimer, the `edited`/`edit_failed` handlers, and cancel().
        stopCaptureAndRestoreMedia()
        captureStartTimer?.invalidate()
        captureStartTimer = nil
        transcribeTimer?.invalidate()
        transcribeTimer = nil
        errorRetryAction = nil
        errorRetryIntent = retryIntent
        hud.model.retryTitle = "Retry"
        NSLog("Velora: error HUD — %@", message)
        sounds.play(cue)
        hud.transition(to: .error(message))
        phase = .idle
        failExternalRequest(
            for: failedSession, error: .unavailable(message))
    }

    // MARK: - Engine events

    /// Routed here by the AppDelegate from the supervisor.
    func handleEngineEvent(_ event: EngineEvent) {
        // Action Mode replies are addressed by their own request id and never
        // belong to a dictation session.
        switch event {
        case .actionTurn, .actionFailed:
            actionsStorage?.handle(event)
            return
        default:
            break
        }
        switch event {
        case .editPhase(let id, let editPhase, let stallAfterS):
            guard pendingEdit?.id == id,
                  editDeadline.receive(id: id, phase: editPhase,
                                       budget: stallAfterS, now: now()) else { return }
            armEditWatchdog()

        case .finalizeStarted(let session, let stallAfterS):
            guard session == sessionID, phase == .transcribing,
                  session != cancelledSessionID else { return }
            hud.model.transcribeProgress = "Transcribing…"
            armTranscribeTimeout(after: stallAfterS)

        case .finalizeProgress(let session, let stage, let completed, let total,
                               let stallAfterS):
            guard session == sessionID, phase == .transcribing,
                  session != cancelledSessionID else { return }
            cleanupLabelWork?.cancel()
            cleanupLabelWork = nil
            if stage == "cleanup_load", completed < total, !hud.model.showsMultiStepProgress {
                // Keep quick warm loads quiet; a cold load must name what is actually waiting.
                hud.model.transcribeProgress = "Transcribing…"
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.sessionID == session, self.phase == .transcribing,
                          self.cancelledSessionID != session else { return }
                    self.hud.model.showsMultiStepProgress = true
                    self.hud.model.transcribeProgress = "Loading writing model…"
                }
                cleanupLabelWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.cleanupLabelDelay, execute: work)
            } else if stage == "recovery", !hud.model.showsMultiStepProgress {
                hud.model.transcribeProgress = "Transcribing…"
            } else if stage == "stt", total > 0 {
                let percent = min(100, max(0, Int(Double(completed) / Double(total) * 100)))
                lastSTTProgressPercent = max(lastSTTProgressPercent, percent)
                hud.model.transcribeProgress = Self.progressLabel(
                    stage: stage, completed: lastSTTProgressPercent, total: 100)
            } else {
                hud.model.transcribeProgress = Self.progressLabel(
                    stage: stage, completed: completed, total: total)
            }
            if (stage == "stt" && total - completed > Self.multiStepSTTSamples)
                || stage == "stt_window"
                || (stage == "cleanup" && total > 1) {
                hud.model.showsMultiStepProgress = true
            }
            armTranscribeTimeout(after: stallAfterS)

        case .sessionRoute(let session, _, let language, let fallback):
            guard session == sessionID, phase != .idle, session != cancelledSessionID else { return }
            let previous = hud.model.sessionContext
            hud.model.routeStatus = fallback ?? "Speech language: " + language
            modeSwitch.routeFallback = fallback != nil
            modeSwitch.routeSuffix = fallback == nil ? " · " + String(language.prefix(12)) : nil
            if let previous {
                hud.model.sessionContext = previous.with(
                    modeName: routedChipName(base: modeSwitch.effective ?? previous.modeName))
            }
            if fallback != nil { ActivityStore.shared.record(.modelFallback) }

        case .partial(let session, let text, let confirmed, let tentative):
            guard session == sessionID, phase != .idle else { return }
            // Ordinary dictation keeps provisional Whisper output out of the
            // HUD and target. Stream Typing alone owns an exact live range and
            // may replace it; the authoritative final still wins below.
            if let stream = streamSession, stream.session == session {
                stream.draft.update(confirmed, mode: stream.mode)
                if stream.draft is StreamPreviewTypingSession {
                    hud.model.liveConfirmed = confirmed
                    hud.model.liveTentative = tentative
                    hud.model.liveTranscript = text
                }
            } else if sessionShowsLiveWords {
                hud.model.liveConfirmed = confirmed
                hud.model.liveTentative = tentative
                hud.model.liveTranscript = text
            }

        case .transcript(let session, let raw, let ms):
            if let idx = inFlightSendSegments.firstIndex(where: { $0.session == session }) {
                inFlightSendSegments[idx].rawTranscript = raw
                inFlightSendSegments[idx].sttMs = ms > 0 ? ms : nil
                return
            }
            guard session == sessionID else { return }
            rawTranscript = raw
            sttMs = ms > 0 ? ms : nil

        case .recordingAutoStopped(let session, let durationS, let limitS):
            guard session == sessionID, phase != .idle else { return }
            let alreadyStopping = stopEnqueuedSession == session
            recordingDurationMs = max(
                recordingDurationMs ?? 0,
                Int(max(0, durationS) * 1_000))
            autoStopLimitSeconds = limitS > 0
                ? limitS
                : config.portableEngineSettings.maximumRecordingSeconds
            stopEnqueuedSession = session
            if isRecording {
                sounds.play(.preStop)
                stopCaptureAndRestoreMedia()
            }
            hud.transition(to: .transcribing)
            phase = .transcribing
            if !alreadyStopping {
                armTranscribeTimeout()
            }

        case .final(
            let session, let text, let raw, let mode, let cleanupMs,
            let cleanupWallMs, let cleanupApplied, let totalMs, let audio,
            let autoStopped, let gapCount, let gapSeconds, let contextUsed
        ):
            if let idx = inFlightSendSegments.firstIndex(where: { $0.session == session }) {
                let segment = inFlightSendSegments.remove(at: idx)
                hud.model.inRecordingSendPendingCount = inFlightSendSegments.count
                let effectiveRaw = raw.isEmpty ? (segment.rawTranscript ?? text) : raw
                handleInRecordingSendFinal(
                    segment: segment,
                    text: text,
                    raw: effectiveRaw,
                    mode: mode,
                    cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    totalMs: totalMs,
                    audio: audio)
                return
            }
            // Honor a valid final for the CURRENT session even if phase drifted
            // from .transcribing — a missed hotkeyUp can leave us in .recording,
            // or a timeout can have reset us to .idle. The only final we refuse
            // is one for a session the user explicitly cancelled. Never silently
            // lose a real transcription.
            guard session == sessionID,
                  session != cancelledSessionID,
                  session != consumedSessionID
            else {
                NSLog("Velora: ignoring final for session=%@ (current=%@ cancelled=%@ consumed=%@)",
                      session, sessionID, cancelledSessionID ?? "none", consumedSessionID ?? "none")
                return
            }
            logStopStage(.finalReceived, session: session)
            // The engine says which context it actually used; trust it over
            // the guess made at the start of the take.
            hud.model.contextBadges = HUDContextBadges(contextUsed: contextUsed)
            failedWindowCount = gapCount
            failedWindowS = gapSeconds
            if graceSessionID == session {
                graceSessionID = nil
                graceTimer?.invalidate()
                graceTimer = nil
            }
            // Engine auto-stop can finish without the ordinary stop callback.
            glossarySession.cancel()
            let effectiveRaw = raw.isEmpty ? (rawTranscript ?? text) : raw
            if LateFinalPolicy.preserveDuringEdit(
                finalSession: session,
                hasPendingEdit: pendingEdit != nil,
                protectedSession: protectedLateFinalSessionID
            ) {
                if protectedLateFinalSessionID == session {
                    protectedLateFinalSessionID = nil
                }
                consumedSessionID = session
                timeoutErrorAt = nil
                transcribeTimer?.invalidate()
                transcribeTimer = nil
                recordHistory(
                    text: text, raw: effectiveRaw, context: sessionContext,
                    mode: mode, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: totalMs, audio: audio)
                NSLog(
                    "Velora: preserved late final during selection edit — session=%@",
                    session)
                return
            }
            if terminating {
                // The bounded quit timer may already have released AppKit.
                // Never turn its late final into a paste; the unacknowledged
                // engine spool is the recovery source on the next launch.
                guard session == terminationSession else { return }
                consumedSessionID = session
                transcribeTimer?.invalidate()
                transcribeTimer = nil
                let persisted = history.insertForTermination(makeHistoryRecord(
                    text: text, raw: effectiveRaw, context: sessionContext,
                    mode: mode, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: totalMs, audio: audio))
                if !persisted {
                    NSLog("Velora: termination history insert failed session=%@", session)
                    return
                }
                ackFinalAudio(audio, session: session)
                finishTermination()
                return
            }
            // Grace-bounded auto-insertion: a much later result must not land
            // in whatever the user is doing now, but it must not disappear.
            // Preserve it in History + clipboard and show a compact notice.
            let arrivedTooLate = timeoutErrorAt.map {
                now().timeIntervalSince($0) > Self.lateFinalGrace
            } ?? false
            if arrivedTooLate {
                NSLog("Velora: preserving late final without auto-paste — session=%@", session)
            }
            timeoutErrorAt = nil
            consumedSessionID = session  // one insertion per session; block duplicates
            NSLog("Velora: engine final session=%@ chars=%ld phase=%@", session, text.count, phase.label)
            transcribeTimer?.invalidate()
            transcribeTimer = nil
            // If we never observed the stop edge, capture is still running — stop
            // it now so the mic releases and we don't keep streaming audio.
            if isRecording {
                recordingDurationMs = elapsedRecordingMs
                stopCaptureAndRestoreMedia()
            }
            let recordingLimitSeconds = autoStopLimitSeconds
                ?? config.portableEngineSettings.maximumRecordingSeconds
            autoStopLimitSeconds = nil
            if autoStopped || recordingLimitStoppedSessionID == session {
                pendingTakeEndNotice = .recordingLimit(seconds: recordingLimitSeconds)
                recordingLimitNoticeScheduled = false
            } else if microphoneLostSessionID == session {
                pendingTakeEndNotice = .microphoneLost(
                    keptWords: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                recordingLimitNoticeScheduled = false
            }
            recordingLimitStoppedSessionID = nil
            // Safe Voice Edit: this session's transcript is an INSTRUCTION for
            // the captured selection, never text to paste.
            if StreamTypingFinalPolicy.shouldDeferFinal(
                session: session,
                cancellationSession: streamCancellation?.session
            ) {
                deferredStreamFinal = DeferredStreamFinal(
                    session: session, text: text, raw: effectiveRaw, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs, finalizationMs: totalMs,
                    audio: audio,
                    allowAutomaticInsertion: !arrivedTooLate)
                return
            }
            if let edit = editSession, edit.session == session {
                editSession = nil
                let instruction = (raw.isEmpty ? text : raw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                sendEditCommand(
                    selection: edit.selection,
                    bundleID: edit.bundleID,
                    instruction: instruction,
                    kind: .voiceEdit)
                ackFinalAudio(audio, session: session)
                return
            }
            if let stream = streamSession, stream.session == session {
                finishStreamInsertion(
                    stream: stream,
                    text: text,
                    raw: effectiveRaw,
                    mode: mode,
                    cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: totalMs,
                    audio: audio)
                return
            }
            if deliveringSendSegment || !sendDeliveryQueue.isEmpty {
                enqueueSendDelivery { [weak self] done in
                    guard let self else { done(); return }
                    self.finishInsertion(
                        text: text, raw: effectiveRaw,
                        mode: mode, cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                        cleanupWallMs: cleanupWallMs, finalizationMs: totalMs, audio: audio,
                        allowAutomaticInsertion: !arrivedTooLate)
                    self.schedulePendingRecordingLimitNotice()
                    done()
                }
            } else {
                finishInsertion(
                    text: text, raw: effectiveRaw,
                    mode: mode, cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs, finalizationMs: totalMs, audio: audio,
                    allowAutomaticInsertion: !arrivedTooLate)
                schedulePendingRecordingLimitNotice()
            }

        case .reprocessed(
            let id, _, let raw, let text, let mode, _,
            let sttMs, let cleanupMs, let cleanupApplied, let cleanupWallMs
        ):
            if let id, let session = interruptedRows[id] {
                guard history.updateAfterReprocess(
                    id: id, raw: raw, final: text, mode: mode,
                    sttMs: sttMs, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied, cleanupWallMs: cleanupWallMs
                ) else {
                    interruptedRows.removeValue(forKey: id)
                    showNotice(
                        symbol: "waveform.badge.exclamationmark",
                        message: "Audio saved. Retry in History")
                    break
                }
                interruptedRows.removeValue(forKey: id)
                supervisor.send(["cmd": "ack_interrupted", "session": session])
                showNotice(
                    symbol: "waveform.badge.checkmark",
                    message: "Recovered interrupted dictation")
                break
            }
            // Only the menubar "Reformat Last as…" path is handled here; the
            // History tab consumes its own reprocess replies via notification.
            if let id, pendingReformat?.id == id {
                applyReformat(
                    id: id, raw: raw, text: text, mode: mode,
                    sttMs: sttMs, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied, cleanupWallMs: cleanupWallMs)
            } else if let id, modeSwitch.pendingRetry?.historyID == id {
                applyRetryResult(
                    id: id, raw: raw, text: text, mode: mode,
                    sttMs: sttMs, cleanupMs: cleanupMs,
                    cleanupApplied: cleanupApplied, cleanupWallMs: cleanupWallMs)
            }

        case .reprocessFailed(let id, let error, _):
            if let id, interruptedRows.removeValue(forKey: id) != nil {
                showNotice(
                    symbol: "waveform.badge.exclamationmark",
                    message: "Audio saved. Retry in History")
                break
            }
            if let id, modeSwitch.pendingRetry?.historyID == id {
                modeSwitch.pendingRetry = nil
                showError("Retry failed: \(error)")
                break
            }
            guard let id, pendingReformat?.id == id else { break }
            pendingReformat = nil
            showError("Reformat failed: \(error)")

        case .recoveryBusy(let session, _):
            guard session == sessionID else { break }
            countRecoveryRestart()
            showError("Recovery stalled. Engine restarting")
            supervisor.restartForStall()

        case .interrupted(let session, _):
            guard session == terminationSession else { break }
            finishTermination()

        case .interruptedDictation(let session, let audio, let durationS):
            recoverInterrupted(session: session, audio: audio, durationS: durationS)

        case .interruptedAck:
            break

        case .cancelled(let session):
            guard cancelGraceSessionID == session else { break }
            cancelGraceSessionID = nil
            cancelGraceTimer?.invalidate()
            cancelGraceTimer = nil

        case .edited(let id, let text, let applied, let ms, let reason):
            guard let pending = pendingEdit, pending.id == id else { break }
            pendingEdit = nil
            editTimer?.invalidate()
            editTimer = nil
            editDeadline.clear()
            if phase == .editing { phase = .idle }
            applyEdit(pending: pending, text: text, applied: applied, ms: ms, reason: reason)

        case .editFailed(let id, let error, let code):
            guard let pending = pendingEdit, pending.id == id else { break }
            let retryIntent = pending.kind.retryIntent
            pending.selection.discardMutableIdentity()
            pendingEdit = nil
            editTimer?.invalidate()
            editTimer = nil
            editDeadline.clear()
            if phase == .editing { phase = .idle }
            switch code {
            case "busy":
                showError(
                    "Busy. Try the edit again",
                    retryIntent: retryIntent)
            case "cleanup_unavailable":
                showError(
                    "Writing model still loading",
                    retryIntent: retryIntent)
            case "cleanup_timeout":
                showError(
                    "Writing model timed out",
                    retryIntent: retryIntent)
            default:
                showError(error, retryIntent: retryIntent)
            }

        case .error(let session, let message):
            if let session,
               let idx = inFlightSendSegments.firstIndex(where: { $0.session == session }) {
                inFlightSendSegments.remove(at: idx)
                hud.model.inRecordingSendPendingCount = inFlightSendSegments.count
                NSLog("Velora: mid-recording send segment %@ failed: %@", session, message)
                if isRecording {
                    hud.model.flashInRecordingSend("Send failed")
                }
                break
            }
            // Only errors scoped to the active session may end the dictation;
            // global or foreign-session errors are logged and ignored.
            if session == sessionID, phase != .idle {
                if pendingEdit != nil {
                    cancelPendingEditForError(message)
                } else {
                    showError(message)
                }
            } else {
                NSLog("Velora: engine error (session %@): %@", session ?? "none", message)
            }

        default:
            break
        }
    }

    /// Routed here by the AppDelegate on supervisor state changes: an engine
    /// crash or disconnect mid-dictation fails fast instead of leaving the
    /// user hanging until the transcribe timeout.
    func handleEngineStateChange(_ state: EngineSupervisor.State) {
        switch state {
        case .ready, .connecting:
            return
        case .stopped, .launching, .degraded:
            graceSessionID = nil
            graceTimer?.invalidate()
            graceTimer = nil
            cancelGraceSessionID = nil
            cancelGraceTimer?.invalidate()
            cancelGraceTimer = nil
            interruptedRows.removeAll()
            inFlightSendSegments.removeAll()
            sendDeliveryQueue.removeAll()
            deliveringSendSegment = false
            sentSegmentCountInTake = 0
            hud.model.inRecordingSendPendingCount = 0
            hud.model.clearInRecordingSendFlash()
            guard phase != .idle else { return }
            if pendingEdit != nil {
                cancelPendingEditForError("Engine restarting")
            } else {
                showError("Engine restarting")
            }
        }
    }

    private func cancelPendingEditForError(_ message: String) {
        // pendingEdit is created only after the raw instruction final has set
        // consumedSessionID, so clearing it here blocks both a stale `.edited`
        // response and any duplicate raw final from reaching normal insertion.
        let retryIntent = pendingEdit?.kind.retryIntent ?? .voiceEdit
        if let pending = pendingEdit {
            pending.selection.discardMutableIdentity()
            supervisor.send(["cmd": "edit_cancel", "id": pending.id])
            pendingEdit = nil
        }
        editTimer?.invalidate()
        editTimer = nil
        editDeadline.clear()
        showError(message, retryIntent: retryIntent)
    }

    /// What this take does to other audio, from the microphone it will open and
    /// the user's preference.
    ///
    /// The mode-level override is part of the policy table but has no field in a
    /// mode file yet (recipes reject unknown keys), so it is passed as nil here;
    /// wiring it is a mode schema plus editor change, not a policy change.
    private func playbackPlan() -> PlaybackPlan {
        // The chosen microphone, else whatever the system default is right now.
        // Deliberately not a full AVFoundation discovery: this runs on the
        // hotkey path, and the rule only needs to know whether the microphone
        // and the output are the same Bluetooth device.
        let micUID = config.inputDeviceUID ?? AudioInputDevices.systemDefaultUID()
        return PlaybackPolicy.decide(PlaybackProbe.evidence(
            micUID: micUID, soundWhileRecording: config.soundWhileRecording))
    }

    /// What losing the microphone means for the take in progress. Capture
    /// asks it before moving the take to another device, and the loss handler
    /// asks it again, so the two can never disagree about one take.
    private func microphoneLossOutcome() -> MicrophoneLossPolicy.Outcome {
        let session = sessionID
        return MicrophoneLossPolicy.outcome(for: MicrophoneLossPolicy.Take(
            isVoiceEdit: editSession?.session == session,
            isAction: actionSession == session,
            isAutoSend: autoSendSession == session,
            isExternalRequest: externalRequest?.session == session))
    }

    /// The take's microphone is gone and capture did not continue it: no
    /// other device can record, or this take must not be spliced from two.
    /// The words already captured are still the user's.
    private func microphoneLostWhileRecording(_ reason: String) {
        let lostSession = sessionID
        switch microphoneLossOutcome() {
        case .cancel:
            veloraLog("Velora: microphone lost session=\(lostSession) (\(reason)); cancelled")
            supervisor.send(["cmd": "cancel", "session": lostSession])
            cancelledSessionID = lostSession
            showError("Microphone disconnected")
        case .transcribeCaptured:
            veloraLog(
                "Velora: microphone lost session=\(lostSession) (\(reason)); "
                    + "transcribing what was captured")
            microphoneLostSessionID = lostSession
            stopAndTranscribe()
        }
    }

    /// A take from a lid-closed built-in microphone records exact digital
    /// silence: the device is hardware-disconnected, not quiet. Switch to
    /// another connected microphone for the rest of the same take, once.
    ///
    /// Capture can see the silence but not the lid, so the decision lives in
    /// `DeadInputRescue` and takes the context only this layer has.
    private func rescueDeadInput(seconds: TimeInterval) {
        // Only a take that is still recording can be rescued: once the user has
        // stopped, the audio is already on its way to the engine.
        guard isRecording, let device = capture.device else { return }
        let devices = AudioInputDevices.displayList()
        let alternate = MicrophoneSelection.alternate(
            to: device.uid,
            devices: devices,
            systemDefaultUID: AudioInputDevices.systemDefaultUID(),
            excludedUIDs: config.excludedInputDeviceUIDs)
        let decision = DeadInputRescue.decide(DeadInputRescue.Evidence(
            deviceIsBuiltIn: device.isBuiltIn,
            lidClosed: LidState.isClosed() == true,
            silentSeconds: seconds,
            alternateUID: alternate,
            alreadyAttempted: deadInputRescueAttempted))
        switch decision {
        case .keep(let reason):
            veloraLog(
                "Velora: dead-input check kept \(device.name) after "
                    + String(format: "%.1f", seconds) + "s of silence — " + reason)
        case .switchTo(let uid):
            deadInputRescueAttempted = true
            let name = devices.first(where: { $0.uid == uid })?.name ?? "another microphone"
            veloraLog(
                "Velora: dead-input rescue — \(device.name) delivered "
                    + String(format: "%.1f", seconds) + "s of digital silence; "
                    + "switching to \(name)")
            let rescueSession = sessionID
            capture.replaceInput(to: uid) { [weak self] switched in
                guard let self else { return }
                // The take may have ended, or a new one may have started, while
                // the swap ran. Its outcome is not this take's to announce.
                guard self.sessionID == rescueSession else { return }
                guard switched else {
                    self.showNotice(symbol: "mic.slash", message: "Microphone is silent")
                    return
                }
                self.showNotice(
                    symbol: "mic.and.signal.meter", message: "Switched to \(name)")
            }
        }
    }

    /// HUD copy for an empty final of the current take, from what its mic
    /// delivered. Logged with the level, so a dead input shows up in
    /// velora-app.log without the user measuring their recordings.
    private func emptyFinalMessage(for trimmed: String) -> String? {
        let level = takeLevelSession == sessionID ? capture.lastTakeLevel : nil
        guard let message = DictationOutputFailure.message(for: trimmed, level: level) else {
            return nil
        }

        let measured = level.map {
            String(format: "peak=%.6f loudest_rms=%.6f", $0.peak, $0.loudestChunkRMS)
        } ?? "level=unknown"
        veloraLog("Velora: empty final session=\(sessionID) \(measured) -> \(message)")
        return message
    }

    private func finishInsertion(
        text: String,
        raw: String,
        mode: String?,
        cleanupMs: Int?,
        cleanupApplied: Bool?,
        cleanupWallMs: Int?,
        finalizationMs: Int?,
        audio: String?,
        allowAutomaticInsertion: Bool = true,
        finalOutputAlreadyStaged: Bool = false,
        historyAlreadyRecorded: Bool = false,
        expectedTargetElement: AXUIElement? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = sessionContext
        let isAutoSendSession = autoSendSession == sessionID
        if isAutoSendSession {
            autoSendSession = nil
        }
        // What this take was dictated in, read before anything can end it.
        let pickedMode = modeSwitch.override
        let modeAutoSends = ordinaryDictationSession == sessionID
            && modeSwitch.modeAutoSends(
                reported: mode, choice: ModeRuleStore.shared.choice(named:))

        if let request = externalRequest, request.session == sessionID {
            let durationMs = recordingDurationMs ?? elapsedRecordingMs
            if let message = emptyFinalMessage(for: trimmed) {
                if audio != nil {
                    recordHistory(
                        text: "", raw: raw, context: context, mode: mode,
                        cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                        cleanupWallMs: cleanupWallMs,
                        finalizationMs: finalizationMs, audio: audio)
                }
                externalRequest = nil
                phase = .idle
                showError(finalNotice(message), cue: DictationOutputFailure.cue(for: message))
                request.completion(.failure(.unavailable(finalNotice(message))))
            } else {
                recordHistory(
                    text: text, raw: raw, context: context, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
                externalRequest = nil
                phase = .idle
                showNotice(symbol: "waveform.badge.checkmark",
                           message: finalNotice("Sent to local agent"))
                request.completion(.success(ExternalDictationResult(
                    text: text, mode: mode, durationMs: durationMs)))
            }
            return
        }

        if let session = actionSession, session == sessionID {
            actionSession = nil
            // Raw mode: `raw` is what the user said, before any formatting. The
            // planner is matching names and app names, so verbatim wins.
            let command = (raw.isEmpty ? trimmed : raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard LateFinalPolicy.commandMayExecute(
                allowAutomaticInsertion: allowAutomaticInsertion
            ) else {
                phase = .idle
                showNotice(
                    symbol: "exclamationmark.arrow.triangle.2.circlepath",
                    message: "Too late. Action skipped")
                ackFinalAudio(audio, session: session)
                return
            }
            if audio != nil {
                recordHistory(
                    text: command, raw: raw, context: context, mode: "Action",
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
            }
            phase = .idle
            runVoiceAction(command)
            return
        }

        // Commands are recognized before the late-final empty-text gate: a
        // cleanup model may intentionally remove the words "scratch that".
        // Once automatic delivery is disallowed, report the command without
        // executing Return/Undo or copying its literal words. A clipboard-only
        // take presses nothing: its words are copied as said.
        if let command = sessionIntent.voiceCommand(
            text: trimmed, raw: raw, enabled: config.voiceCommands && mode != "Snippet") {
            if !MicrophoneLossPolicy.commandMayExecute(
                takeEndedByLoss: microphoneLostSessionID == sessionID
            ) {
                skipCommandAfterMicrophoneLoss()
            } else if LateFinalPolicy.commandMayExecute(
                allowAutomaticInsertion: allowAutomaticInsertion
            ) {
                executeVoiceCommand(command)
            } else {
                phase = .idle
                showNotice(
                    symbol: "exclamationmark.arrow.triangle.2.circlepath",
                    message: finalNotice("Too late. Command skipped"))
            }
            ackFinalAudio(audio, session: sessionID)
            return
        }

        if !allowAutomaticInsertion {
            if let message = emptyFinalMessage(for: trimmed) {
                if audio != nil {
                    recordHistory(
                        text: "", raw: raw, context: context, mode: mode,
                        cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                        cleanupWallMs: cleanupWallMs,
                        finalizationMs: finalizationMs, audio: audio)
                }
                showError(finalNotice(message), cue: DictationOutputFailure.cue(for: message))
            } else {
                inserter.stageFinalOutput(text)
                recordHistory(
                    text: text, raw: raw, context: context, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
                phase = .idle
                showNotice(
                    symbol: failedWindowCount > 0
                        ? "exclamationmark.triangle.fill" : "doc.on.clipboard.fill",
                    message: finalNotice("Too late. Copied instead"))
            }
            return
        }

        if let message = emptyFinalMessage(for: trimmed) {
            if sentSegmentCountInTake > 0 {
                // User already sent one or more messages via Space during this
                // take and then pressed the dictation hotkey to finish without
                // speaking anything further — close cleanly with no error.
                sentSegmentCountInTake = 0
                ackFinalAudio(audio, session: sessionID)
                phase = .idle
                hud.transition(to: .hidden(.cancel))
                return
            }
            // A real recording that survives to `final` must never disappear
            // without feedback. The engine already retried recoverable prompt
            // hallucinations; retain archived audio so History can reprocess it.
            if audio != nil {
                recordHistory(
                    text: "", raw: raw, context: context, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
            }
            showError(finalNotice(message), cue: DictationOutputFailure.cue(for: message))
            return
        }
        sentSegmentCountInTake = 0

        // Clipboard delivery is the invariant; synthetic paste/typing is only
        // the convenience layer. Staging here covers own-window, paste,
        // typing, permission, secure-input, focus-change, and silent Command-V
        // failures while whole-utterance voice commands above remain commands
        // rather than copied prose.
        StreamFinalOutputStagingPolicy.stage(
            text, alreadyStaged: finalOutputAlreadyStaged,
            write: { inserter.stageFinalOutput(
                $0, restoringPreviousClipboard: sessionDeliveryPreference == .pasteAndRestore) })
        if !finalOutputAlreadyStaged {
            logStopStage(.clipboardStaged, session: sessionID)
        }

        // Own-window insertion (onboarding try-it): the TextEditor lives inside
        // Velora's own window. AppContextTracker deliberately ignores Velora's
        // own activations, so `context.bundleID` is some *other* app while the
        // real frontmost is us — the "focus changed" guard below would always
        // divert to the clipboard and nothing would land in the box. When we
        // ourselves are frontmost, insert straight into our key window's
        // focused text view via the responder chain (zero TCC), skip the
        // fallback, and still fire the inserted notification.
        //
        // A Home take, or one started over Velora's window, with no text field
        // to take it is a plain copy (staged above) with a neutral notice;
        // the checks below would call it "Focus changed", a failure.
        let ownWindowOutcome = OwnWindowFinal.deliver(
            text,
            intent: sessionIntent,
            veloraInFront: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                == DictationRecord.ownBundleID,
            historyAlreadyRecorded: historyAlreadyRecorded,
            typeIntoOwnWindow: { inserter.insertIntoOwnWindow(text, mode: mode) },
            recordHistory: {
                recordHistory(
                    text: text, raw: raw, context: context, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
            },
            typed: {
                inserter.restoreClipboardAfterSuccessfulDelivery()
                logStopStage(.inserted, session: sessionID)
                NSLog("Velora: insert method=own-window session=%@ chars=%ld", sessionID, text.count)
                errorRetryAction = nil
                errorRetryIntent = .dictation
                hud.model.retryTitle = "Retry"
                if failedWindowCount > 0 {
                    showNotice(symbol: "exclamationmark.triangle.fill",
                               message: finalNotice("Inserted"))
                } else {
                    hud.transition(to: .inserted)
                }
                phase = .idle
                if failedWindowCount == 0 {
                    scheduleInsertedHide()
                }
            },
            copied: {
                NSLog("Velora: insert method=clipboard (nowhere to type) session=%@", sessionID)
                phase = .idle
                showNotice(
                    symbol: failedWindowCount > 0
                        ? "exclamationmark.triangle.fill" : "doc.on.clipboard.fill",
                    message: finalNotice("Copied to clipboard"))
            })
        guard ownWindowOutcome == .targetApp else {
            return
        }

        // Recheck the target immediately before synthesizing input: the
        // Accessibility grant may be missing (posting CGEvents would silently
        // no-op), focus may have moved, or a secure field taken over while
        // transcribing. Never paste/type blind — fall back to the clipboard
        // and tell the user.
        let trusted = Permissions.accessibilityGranted
        let canPost = TextInserter.canPostEvents
        var fallbackMessage: String?
        var isPermissionFallback = false
        if !trusted || !canPost {
            NSLog(
                "Velora: insertion blocked — accessibility trusted=%@ canPostEvents=%@",
                trusted ? "yes" : "no", canPost ? "yes" : "no")
            fallbackMessage = "Needs Accessibility. Copied"
            isPermissionFallback = true
        } else if secureInputActive() {
            fallbackMessage = "Secure field. Copied"
        } else if let target = context?.bundleID,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier != target {
            fallbackMessage = "Focus changed. Copied"
        }

        if let fallbackMessage {
            ActivityStore.shared.record(.deliveryBlocked)
            NSLog("Velora: insert fallback session=%@ — %@", sessionID, fallbackMessage)
            errorRetryAction = nil
            errorRetryIntent = .dictation
            hud.model.retryTitle = "Retry"
            if isPermissionFallback {
                // The error HUD's action button opens the Accessibility pane
                // (after re-registering the TCC prompt for this signature).
                hud.model.retryTitle = "Open Settings"
                errorRetryAction = {
                    Permissions.promptAccessibility()
                    Permissions.openAccessibilitySettings()
                }
            }
            sounds.play(.error)
            hud.transition(to: .error(finalNotice(fallbackMessage)))
            phase = .idle
            if StreamTypingFinalPolicy.shouldRecordHistory(
                alreadyRecorded: historyAlreadyRecorded
            ) {
                recordHistory(
                    text: text, raw: raw, context: context, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio)
            }
            return
        }

        if StreamTypingFinalPolicy.shouldRecordHistory(
            alreadyRecorded: historyAlreadyRecorded
        ) {
            recordHistory(
                text: text, raw: raw, context: context, mode: mode,
                cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                cleanupWallMs: cleanupWallMs,
                finalizationMs: finalizationMs, audio: audio)
        }

        let session = sessionID
        let autoSendDecision = AutoSendPolicy.decide(
            requested: isAutoSendSession || modeAutoSends,
            deliveryMode: sessionDeliveryPreference,
            targetBundleID: context?.bundleID,
            targetAppName: context?.appName,
            blockedApps: config.autoSendBlockedApps,
            sendKey: config.autoSendKey,
            allowAutomaticInsertion: allowAutomaticInsertion,
            isVoiceCommand: false,
            textIsEmpty: trimmed.isEmpty)
        inserter.insert(
            text,
            targetBundleID: context?.bundleID,
            mode: mode,
            expectedTargetElement: expectedTargetElement
        ) { [weak self] inserted in
            guard let self else { return }
            guard inserted else {
                self.phase = .idle
                self.sounds.play(.error)
                self.showNotice(
                    symbol: "doc.on.clipboard.fill",
                    message: self.finalNotice("Interrupted. Copied"))
                return
            }
            self.inserter.restoreClipboardAfterSuccessfulDelivery()
            self.logStopStage(.inserted, session: session)
            self.lastInsertion = (bundleID: context?.bundleID, at: Date())
            self.captureLearningBaseline(
                text: text, bundleID: context?.bundleID, session: session)
            NotificationCenter.default.post(name: .veloraDictationInserted, object: text)

            switch autoSendDecision {
            case .skipped:
                self.noteVerifiedInsertion(
                    text: text, session: session, context: context,
                    mode: mode, pickedMode: pickedMode, hasAudio: audio != nil)
                if self.failedWindowCount > 0 {
                    self.showNotice(
                        symbol: "exclamationmark.triangle.fill",
                        message: self.finalNotice("Inserted"))
                } else {
                    self.hud.transition(to: .inserted)
                }
                self.phase = .idle
                if self.failedWindowCount == 0 {
                    self.scheduleInsertedHide()
                }

            case .blockedByApp(let appName):
                self.phase = .idle
                self.showNotice(
                    symbol: "paperplane.slash",
                    message: self.finalNotice("Pasted — auto-send off for \(appName)"))

            case .send(let sendKey):
                // Use selectionSnapshot (presses/clicks only), NOT snapshot():
                // lifting a held Push-to-Talk modifier (Right ⌥ / ⌃ / ⇧) right
                // after triggering Send emits a keyReleased event that must not
                // abort the pending Return.
                let generationBeforeSettle = UserInputActivity.selectionSnapshot()
                let settle = AutoSendPolicy.settleDelay(
                    targetBundleID: context?.bundleID,
                    typingFallbackApps: self.config.typingFallbackApps)
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
                    guard let self else { return }
                    let safeToSend = UserInputActivity.selectionSnapshot() == generationBeforeSettle
                        && !self.secureInputActive()
                        && TextInserter.deliveryAllowed(
                            targetBundleID: context?.bundleID,
                            targetElement: expectedTargetElement)
                    if safeToSend, self.inserter.pressKey(36, flags: sendKey.cgFlags) {
                        self.inserter.resetContinuationContext()
                        let label = (context?.appName?.isEmpty == false)
                            ? "Sent to \(context!.appName!)" : "Sent"
                        self.showNotice(
                            symbol: "paperplane.fill",
                            message: self.finalNotice(label))
                    } else {
                        NSLog("Velora: auto-send skipped after paste — target or input changed")
                        self.showNotice(
                            symbol: "doc.on.clipboard.fill",
                            message: self.finalNotice("Pasted (not sent)"))
                    }
                    self.phase = .idle
                }
            }
        }
    }

    private func finishStreamInsertion(
        stream: (session: String, draft: LiveStreamDraftSession, mode: String?),
        text: String,
        raw: String,
        mode: String?,
        cleanupMs: Int?,
        cleanupApplied: Bool?,
        cleanupWallMs: Int?,
        finalizationMs: Int?,
        audio: String?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let command = StreamTypingFinalPolicy.voiceCommand(
            enabled: config.voiceCommands && mode != "Snippet", text: trimmed, raw: raw
        ) {
            let session = stream.session
            // A command is never draft text. Remove a still-owned provisional
            // revision first, then act only after exact restoration completes.
            // This keeps both the document and clipboard untouched by the
            // words "scratch that" / "new line" themselves.
            cancelStreamDraft { [weak self] result in
                guard let self,
                      session == self.sessionID,
                      session != self.cancelledSessionID
                else { return }
                self.ackFinalAudio(audio, session: session)
                guard MicrophoneLossPolicy.commandMayExecute(
                    takeEndedByLoss: self.microphoneLostSessionID == session
                ) else {
                    self.skipCommandAfterMicrophoneLoss()
                    return
                }
                guard StreamTypingFinalPolicy.commandMayExecute(after: result) else {
                    self.phase = .idle
                    self.showNotice(
                        symbol: "exclamationmark.arrow.triangle.2.circlepath",
                        message: "Draft changed. Command skipped")
                    self.schedulePendingRecordingLimitNotice()
                    return
                }
                self.executeVoiceCommand(command)
                self.schedulePendingRecordingLimitNotice()
            }
            return
        }
        guard DictationOutputFailure.message(for: trimmed) == nil else {
            cancelStreamDraft()
            finishInsertion(
                text: text, raw: raw, mode: mode,
                cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                cleanupWallMs: cleanupWallMs,
                finalizationMs: finalizationMs, audio: audio)
            return
        }

        // The polished final is recoverable before any last live-range
        // replacement. History is committed at the same boundary: cancelling
        // an in-flight AX replacement may restore the original document, but
        // it must never erase the user's completed utterance. Provisional text
        // never enters either durable surface.
        inserter.stageFinalOutput(text)
        recordHistory(
            text: text, raw: raw, context: sessionContext, mode: mode,
            cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs,
            finalizationMs: finalizationMs, audio: audio)
        let session = stream.session
        stream.draft.finish(text, mode: mode ?? stream.mode) { [weak self, weak draft = stream.draft] result in
            guard let self, let draft,
                  session == self.sessionID,
                  session != self.cancelledSessionID,
                  self.streamSession?.draft === draft
            else { return }
            self.streamSession = nil
            switch result {
            case .unavailable:
                // The target never exposed a safely replaceable live range.
                // Fall back to Velora's normal final-only delivery.
                self.finishInsertion(
                    text: text, raw: raw, mode: mode,
                    cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
                    cleanupWallMs: cleanupWallMs,
                    finalizationMs: finalizationMs, audio: audio,
                    finalOutputAlreadyStaged: true,
                    historyAlreadyRecorded: true,
                    expectedTargetElement:
                        stream.draft.finalInsertionTarget?.element)
            case .ownershipLost:
                self.phase = .idle
                self.showNotice(
                    symbol: "doc.on.clipboard.fill",
                    message: self.finalNotice("Cursor moved. Copied"))
            case .applied:
                self.inserter.resetContinuationContext()
                if self.failedWindowCount > 0 {
                    self.showNotice(
                        symbol: "exclamationmark.triangle.fill",
                        message: self.finalNotice("Inserted"))
                } else {
                    self.hud.transition(to: .inserted)
                }
                self.phase = .idle
                self.lastInsertion = (
                    bundleID: self.sessionContext?.bundleID, at: Date())
                self.captureLearningBaseline(
                    text: text,
                    bundleID: self.sessionContext?.bundleID,
                    session: session)
                NotificationCenter.default.post(
                    name: .veloraDictationInserted, object: text)
                if self.failedWindowCount == 0 {
                    self.scheduleInsertedHide()
                }
            }
            self.schedulePendingRecordingLimitNotice()
        }
    }

    private func finishDeferredStreamFinal(
        _ final: DeferredStreamFinal,
        after cancellation: StreamTypingSession.CancellationResult
    ) {
        guard final.session == sessionID,
              final.session != cancelledSessionID else { return }
        if !StreamTypingFinalPolicy.commandMayExecute(after: cancellation),
           StreamTypingFinalPolicy.voiceCommand(
            enabled: config.voiceCommands,
            text: final.text.trimmingCharacters(in: .whitespacesAndNewlines),
            raw: final.raw
           ) != nil {
            phase = .idle
            showNotice(
                symbol: "exclamationmark.arrow.triangle.2.circlepath",
                message: "Draft changed. Command skipped")
            schedulePendingRecordingLimitNotice()
            return
        }
        finishInsertion(
            text: final.text, raw: final.raw, mode: final.mode,
            cleanupMs: final.cleanupMs,
            cleanupApplied: final.cleanupApplied,
            cleanupWallMs: final.cleanupWallMs,
            finalizationMs: final.finalizationMs,
            audio: final.audio,
            allowAutomaticInsertion:
                StreamTypingFinalPolicy.commandMayExecute(after: cancellation)
                    && final.allowAutomaticInsertion)
        schedulePendingRecordingLimitNotice()
    }

    private func recordHistory(
        text: String, raw: String, context: AppContext?, mode: String?,
        cleanupMs: Int?, cleanupApplied: Bool?, cleanupWallMs: Int?,
        finalizationMs: Int?, audio: String?
    ) {
        let record = makeHistoryRecord(
            text: text, raw: raw, context: context, mode: mode,
            cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs, finalizationMs: finalizationMs,
            audio: audio)
        history.insert(record) { [weak self] persisted in
            guard persisted else {
                NSLog("Velora: retaining recovery audio after History insert failure")
                return
            }
            guard let session = record.sessionID else { return }
            self?.ackFinalAudio(audio, session: session)
        }
    }

    private func ackFinalAudio(_ audio: String?, session: String) {
        guard audio != nil else { return }
        supervisor.send(["cmd": "ack_final", "session": session])
    }

    private func makeHistoryRecord(
        text: String, raw: String, context: AppContext?, mode: String?,
        cleanupMs: Int?, cleanupApplied: Bool?, cleanupWallMs: Int?,
        finalizationMs: Int?, audio: String?
    ) -> DictationRecord {
        // A Home take's row names Velora; its engine context names no app.
        let app = sessionIntent.historyContext(context)
        var record = DictationRecord(
            timestamp: Date(),
            bundleID: app?.bundleID,
            appName: app?.appName,
            raw: raw,
            final: text,
            mode: mode,
            durationMs: recordingDurationMs ?? elapsedRecordingMs,
            cleanupMs: cleanupMs,
            cleanupWallMs: cleanupWallMs,
            finalizationMs: finalizationMs,
            audioPath: audio,
            sessionID: sessionID.isEmpty ? nil : sessionID,
            sttMs: sttMs,
            cleanupApplied: cleanupApplied)
        record.failedWindowCount = failedWindowCount
        record.failedWindowS = failedWindowS
        return record
    }

    private var gapMessage: String {
        let seconds = Int(ceil(failedWindowS))
        return "Part of this dictation couldn't be transcribed (\(seconds) seconds)"
    }

    private func finalNotice(_ message: String) -> String {
        // A delivery fallback still needs to disclose missing speech.
        guard failedWindowCount > 0 else { return message }
        return "\(message). \(gapMessage)"
    }

    private var elapsedRecordingMs: Int {
        recordingStart.map { max(0, Int(-$0.timeIntervalSinceNow * 1_000)) } ?? 0
    }

    private func stopCaptureAndRestoreMedia() {
        recordingLimitTimer?.invalidate()
        recordingLimitTimer = nil
        capture.stop()
        // Unconditional: each restore is a no-op when it owes nothing, so
        // toggling the setting mid-recording can't wedge the volume.
        playback.restore()
    }

    private func failExternalRequest(
        for session: String, error: ExternalDictationError
    ) {
        guard let request = externalRequest, request.session == session else { return }
        externalRequest = nil
        request.completion(.failure(error))
    }

    // MARK: - Voice commands

    /// A spoken command on a take its microphone cut short is reported, not
    /// run, and its words are not kept: the same outcome as a command that
    /// arrived too late to act on.
    private func skipCommandAfterMicrophoneLoss() {
        veloraLog("Velora: voice command skipped session=\(sessionID) (microphone lost mid-take)")
        phase = .idle
        // One explanation. The take-end notice would say the words were kept.
        pendingTakeEndNotice = nil
        showNotice(
            symbol: "mic.slash",
            message: finalNotice("Microphone disconnected. Command skipped"))
    }

    /// Executes a whole-utterance voice command instead of pasting it.
    private func executeVoiceCommand(_ command: VoiceCommand) {
        phase = .idle
        guard Permissions.accessibilityGranted, TextInserter.canPostEvents,
              !secureInputActive()
        else {
            NSLog("Velora: voice command refused — cannot post events")
            hud.transition(to: .hidden(.cancel))
            return
        }
        switch command {
        case .undoLastInsertion:
            guard let last = lastInsertion,
                  -last.at.timeIntervalSinceNow <= Self.undoWindow,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == last.bundleID
            else {
                NSLog("Velora: voice command undo — nothing to undo here")
                showNotice(symbol: "xmark.circle.fill", message: "Nothing to undo")
                return
            }
            lastInsertion = nil  // one undo per insertion
            consumePendingLearning()  // never diff-learn from text we removed
            // Resolve semantic Z in the active layout — raw positional
            // keycode 6 would be ⌘W on AZERTY and close the window.
            inserter.pressKey(
                Hotkey.keyCode(for: "z") ?? 6,
                flags: .maskCommand)
            // The undone text is gone; its tail must not shape the next insert.
            inserter.resetContinuationContext()
            NSLog("Velora: voice command — undid last insertion")
            showNotice(symbol: "arrow.uturn.backward.circle.fill", message: "Undone")
        case .pressReturn, .newParagraph:
            // Same focus rail as the paste path: Return into an app the user
            // switched to mid-transcription could send a message or confirm a
            // dialog (review finding).
            if let target = sessionContext?.bundleID,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier != target {
                NSLog("Velora: voice command return — focus changed, skipped")
                hud.transition(to: .hidden(.cancel))
                return
            }
            inserter.pressKey(36)  // kVK_Return
            if command == .newParagraph { inserter.pressKey(36) }
            // The caret moved to a fresh line (or the message was sent) — the
            // prior delivery is no longer adjacent to it.
            inserter.resetContinuationContext()
            NSLog("Velora: voice command — return")
            hud.transition(to: .inserted)
            scheduleInsertedHide()
        }
    }

    /// Transient toast in the dictation flow (replaces whatever the HUD shows).
    private func showNotice(symbol: String, message: String) {
        actionResultTarget = nil
        let noticeSession = sessionID
        hud.transition(to: .notice(symbol: symbol, message: message))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            // Only hide OUR toast — a different notice shown meanwhile keeps
            // its own timer.
            guard let self,
                  case .notice(let s, let m) = self.hud.model.state,
                  s == symbol, m == message
            else { return }
            let next = NoticeDismissal.state(
                takeStillRecording: self.isRecording && self.sessionID == noticeSession)
            self.hud.transition(to: next)
            if next.isHidden { self.flushDeferredLearnedToastIfPossible() }
        }
    }

    private func showActionResult(_ notice: ActionVoiceCompletionNotice) {
        let id = UUID().uuidString
        actionResultTarget = notice.target.map { (id: id, target: $0) }
        hud.transition(to: .actionResult(
            id: id,
            status: notice.ready
                ? .ready
                : (notice.verified ? .verified : .unverified),
            symbol: notice.symbol,
            message: notice.message,
            appName: notice.target?.appName))
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.actionResultTimeout
        ) { [weak self] in
            guard let self,
                  case .actionResult(let currentID, _, _, _, _) = self.hud.model.state,
                  currentID == id
            else { return }
            self.actionResultTarget = nil
            self.hud.transition(to: .hidden(.success))
            self.flushDeferredLearnedToastIfPossible()
        }
    }

    private func openActionTarget(id: String) {
        let inputGeneration = UserInputActivity.snapshot()
        guard case .actionResult(let currentID, _, _, _, _) = hud.model.state,
              currentID == id,
              let stored = actionResultTarget,
              stored.id == id
        else { return }
        actionResultTarget = nil
        hud.transition(to: .hidden(.success))

        if stored.target.pid != nil || stored.target.windowID != nil {
            if stored.target.windowID == nil {
                guard Self.openActionProcess(
                    stored.target, generation: inputGeneration) else {
                    showError("Couldn't open the exact \(stored.target.appName) app")
                    return
                }
                return
            }
            guard stored.target.pid != nil else {
                showError("The exact action app is no longer available")
                return
            }
            let target = stored.target
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let opened = Self.openActionWindow(
                    target, generation: inputGeneration)
                guard !opened else { return }
                DispatchQueue.main.async {
                    self?.showError("Couldn't open the exact \(target.appName) window")
                }
            }
            return
        }

        let bundleID = stored.target.bundleID
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
        }
        guard running.count <= 1 else {
            showError("Multiple copies of \(stored.target.appName) are running")
            return
        }
        if let app = running.first {
            NSApp.yieldActivation(to: app)
            guard app.activate(options: []) else {
                showError("Couldn't open \(stored.target.appName)")
                return
            }
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: bundleID
        ) else {
            showError("Couldn't open \(stored.target.appName)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(
            at: url,
            configuration: configuration
        ) { [weak self] _, error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                self?.showError("Couldn't open \(stored.target.appName)")
            }
        }
    }

    private static func openActionProcess(
        _ target: ActionCompletionTarget,
        generation: UInt64
    ) -> Bool {
        guard generation == UserInputActivity.snapshot(),
              let pid = target.pid, pid > 0,
              let processIdentity = target.processIdentity,
              processIdentity.pid == pid_t(pid),
              processIdentity.isCurrent,
              let app = uniqueActionApp(pid: pid, bundleID: target.bundleID)
        else { return false }
        NSApp.yieldActivation(to: app)
        guard generation == UserInputActivity.snapshot(),
              processIdentity.isCurrent else { return false }
        return app.activate(options: [])
    }

    private static func openActionWindow(
        _ target: ActionCompletionTarget,
        generation: UInt64
    ) -> Bool {
        guard let pid = target.pid, let windowID = target.windowID,
              pid > 0, windowID > 0,
              let processIdentity = target.processIdentity,
              processIdentity.pid == pid_t(pid),
              processIdentity.isCurrent,
              uniqueActionApp(pid: pid, bundleID: target.bundleID) != nil
        else { return false }
        let transport = CuaSocketTransport()
        defer { CuaDriverDaemon.stopIfVeloraStarted() }
        return ActionResultHandoff.open(
            pid: pid, bundleID: target.bundleID, windowID: windowID,
            generation: generation,
            processIsCurrent: { processIdentity.isCurrent },
            activateStrict: {
                guard CuaDriver.isInstalled,
                      CuaDriverDaemon.ensureRunning(transport: transport),
                      case .success(let reply) = transport.call(
                        CuaWindowActivation.tool,
                        arguments: ["pid": pid, "window_id": windowID],
                        timeout: Self.actionOpenTimeout)
                else { return false }
                return CuaWindowActivation.matches(
                    reply, pid: pid, windowID: windowID)
            },
            observe: { actionFront() },
            inputGeneration: UserInputActivity.snapshot,
            sleep: { milliseconds in
                Thread.sleep(
                    forTimeInterval: Double(milliseconds) / 1_000)
            })
    }

    private static func uniqueActionApp(
        pid: Int,
        bundleID: String
    ) -> NSRunningApplication? {
        let resolve: () -> NSRunningApplication? = {
            let matches = NSWorkspace.shared.runningApplications.filter {
                !$0.isTerminated
                    && $0.bundleIdentifier?.caseInsensitiveCompare(bundleID)
                        == .orderedSame
            }
            guard matches.count == 1,
                  Int(matches[0].processIdentifier) == pid else { return nil }
            return matches[0]
        }
        return Thread.isMainThread
            ? resolve()
            : DispatchQueue.main.sync(execute: resolve)
    }

    private static func actionFront() -> ActionResultHandoff.Observation? {
        let observe: () -> ActionResultHandoff.Observation? = {
            guard let front = NSWorkspace.shared.frontmostApplication,
                  let bundleID = front.bundleIdentifier,
                  let rows = CGWindowListCopyWindowInfo(
                    [.optionOnScreenOnly, .excludeDesktopElements],
                    CGWindowID(kCGNullWindowID)) as? [[String: Any]],
                  let first = rows.first(where: {
                      ($0[kCGWindowOwnerPID as String] as? Int)
                          == Int(front.processIdentifier)
                          && ($0[kCGWindowLayer as String] as? Int) == 0
                  }),
                  let windowID = first[kCGWindowNumber as String] as? Int
            else { return nil }
            return ActionResultHandoff.Observation(
                pid: Int(front.processIdentifier),
                bundleID: bundleID,
                windowID: windowID)
        }
        return Thread.isMainThread
            ? observe()
            : DispatchQueue.main.sync(execute: observe)
    }

    private func schedulePendingRecordingLimitNotice(attempt: Int = 0) {
        guard phase == .idle,
              pendingTakeEndNotice != nil,
              !recordingLimitNoticeScheduled
        else { return }
        recordingLimitNoticeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 1 : 0.5)) {
            [weak self] in
            guard let self else { return }
            self.recordingLimitNoticeScheduled = false
            guard self.phase == .idle,
                  let notice = self.pendingTakeEndNotice
            else { return }
            guard self.hud.model.state.isAvailable else {
                // Normal insertion briefly owns the HUD's `.inserted` state,
                // while clipboard/error notices own it for up to 2.2 seconds.
                // Wait for those higher-priority outcomes instead of silently
                // losing the explanation for an automatic duration stop.
                if attempt < 6 {
                    self.schedulePendingRecordingLimitNotice(attempt: attempt + 1)
                }
                return
            }
            self.pendingTakeEndNotice = nil
            self.showNotice(symbol: notice.symbol, message: notice.message)
        }
    }

    /// Keep the compact Copied confirmation readable before it fades.
    private func scheduleInsertedHide() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.hud.model.state == .inserted else { return }
            self.hud.model.recordingStart = nil
            self.hud.transition(to: .hidden(.success))
            self.presentRuleOfferIfDue()
            self.flushDeferredLearnedToastIfPossible()
        }
    }
}

// MARK: - HotkeyMonitorDelegate

extension DictationController: HotkeyMonitorDelegate {
    func nonHotkeyInput() {
        inserter.resetContinuationContext()
        clearSublimeCapture()
        // A click outside the HUD ends the Retry window; one on the strip or
        // the pill is how it is answered.
        if !hud.pointerIsOverHUD { endRetryWindow() }
        // Sublime validates the exact view, selection, text, and buffer revision
        // when applying. Do not discard that stronger identity here: a click on
        // Velora's non-activating HUD is also observed as global mouse input.
    }

    /// V-02: fire-and-forget prewarm on key-down (capped at 1/s) so a
    /// hibernated writing model wakes and warms its prefix while the user speaks.
    private func sendPrewarmIfNeeded() {
        guard supervisor.isReady,
              prewarmThrottle.shouldSend(at: ProcessInfo.processInfo.systemUptime)
        else { return }
        let frontmost = contextTracker.frontmost ?? NSWorkspace.shared.frontmostApplication
        var context: [String: Any] = [:]
        if let bundleID = frontmost?.bundleIdentifier { context["bundle_id"] = bundleID }
        if let appName = frontmost?.localizedName { context["app_name"] = appName }
        supervisor.send(["cmd": "warm", "context": context])
    }

    func hotkeyDown() {
        guard sublimeApplyID == nil else {
            showNotice(symbol: "hourglass", message: "Finishing edit")
            return
        }
        if sublimeCaptureID != nil {
            clearSublimeCapture()
        }
        // Self-heal a wedged transcribe: normally `transcribeTimer` recovers,
        // but a missed event or a hung engine shouldn't strand the hotkey. If
        // we're still transcribing well past the timeout, reset to idle first
        // so this press starts a fresh dictation instead of being swallowed.
        if phase == .transcribing { resetIfStuckTranscribing() }

        switch (config.hotkeyMode, phase) {
        case (.toggle, .idle):
            activeRecordingHoldModifierMask = 0
            sendPrewarmIfNeeded()
            startRecording(locked: true)
        case (.toggle, .starting):
            cancel()
        case (.toggle, .recording):
            stopAndTranscribe()
        case (.toggle, .transcribing):
            break
        case (.toggle, .editing):
            break

        case (.hold, .idle):
            hotkeyDownAt = Date()
            activeRecordingHoldModifierMask = config.hotkey.modifiers & Hotkey.strictModifierMask
            sendPrewarmIfNeeded()
            startRecording(locked: false)
        case (.hold, .starting(locked: true)):
            cancel()
        case (.hold, .starting(locked: false)):
            break
        case (.hold, .recording(locked: true)):
            // Tap while locked → finish.
            stopAndTranscribe()
        case (.hold, .recording(locked: false)), (.hold, .transcribing),
             (.hold, .editing):
            break
        }
    }

    func hotkeyUp() {
        guard config.hotkeyMode == .hold else { return }
        releaseHeldKey()
    }

    /// The hold-to-talk release: a long hold ends the take, a short tap locks
    /// it on. Shared by the main hotkey and a mode's own shortcut.
    private func releaseHeldKey() {
        let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
        if case .starting(locked: false) = phase {
            if heldFor >= Self.tapThreshold {
                stopAfterCaptureStarts = true
            } else {
                phase = .starting(locked: true)
            }
            return
        }
        guard case .recording(locked: false) = phase else { return }

        if heldFor >= Self.tapThreshold {
            stopAndTranscribe()
        } else {
            // Short tap: recording locks on; the next tap (or Esc) ends it.
            NSLog("Velora: tap (%.0f ms) — recording locked on", heldFor * 1000)
            phase = .recording(locked: true)
        }
    }

    // MARK: Mode keys (delegate)

    func modeShortcutDown(_ mode: String) {
        guard sublimeApplyID == nil else { return }
        if phase == .transcribing { resetIfStuckTranscribing() }
        switch phase {
        case .idle:
            guard let shortcut = ModeRuleStore.shared.shortcutHotkeys
                .first(where: { $0.mode.caseInsensitiveCompare(mode) == .orderedSame })
            else { return }
            hotkeyDownAt = Date()
            activeRecordingHoldModifierMask = shortcut.hotkey.modifiers & Hotkey.strictModifierMask
            sendPrewarmIfNeeded()
            startRecording(locked: false, modeOverride: mode)
        case .recording(locked: true):
            stopAndTranscribe()
        case .starting(locked: true):
            cancel()
        default:
            break
        }
    }

    func modeShortcutUp(_ mode: String) {
        releaseHeldKey()
    }

    var modeSwitchArmed: Bool { isModeSwitchEligible }

    func modeSwitchKey(_ key: HUDKey) {
        guard isModeSwitchEligible,
              let target = ModeSwitchKeys.target(
                for: key, order: ModeRuleStore.shared.switchOrder, current: modeSwitch.effective)
        else { return }
        chooseMode(target.name)
    }

    /// Any key-down ends the Retry window and closes its strip; the key
    /// reaches the app untouched.
    func nonHotkeyKeyDown() {
        endRetryWindow()
    }

    func secondaryHotkeyDown(_ role: SecondaryHotkeyRole) {
        switch role {
        case .edit: editHotkeyDown()
        case .proofread: beginProofreadSession()
        case .stream: streamHotkeyDown()
        case .action: actionHotkeyDown()
        case .dictateAndSend: dictateAndSendHotkeyDown()
        case .alternateDictation:
            hotkeyDown()
            if case .starting(locked: false) = phase {
                activeRecordingHoldModifierMask =
                    config.secondDictationHotkey.modifiers & Hotkey.strictModifierMask
                syncInRecordingSendMonitor()
            }
        }
    }

    func secondaryHotkeyUp(_ role: SecondaryHotkeyRole) {
        switch role {
        case .edit: editHotkeyUp()
        case .proofread: break
        case .stream: streamHotkeyUp()
        case .action: actionHotkeyUp()
        case .dictateAndSend: dictateAndSendHotkeyUp()
        case .alternateDictation: hotkeyUp()
        }
    }

    func inRecordingSendPressed() {
        guard isOrdinaryDictationEligibleForInRecordingSend else { return }
        let finishedSession = sessionID
        let nextSession = UUID().uuidString
        let segment = InFlightSendSegment(
            session: finishedSession,
            context: sessionContext,
            deliveryMode: sessionDeliveryPreference,
            rawTranscript: rawTranscript,
            sttMs: sttMs,
            durationMs: elapsedRecordingMs)
        inFlightSendSegments.append(segment)
        sentSegmentCountInTake += 1

        var splitCmd: [String: Any] = [
            "cmd": "split",
            "session": finishedSession,
            "next_session": nextSession,
        ]
        let glossary = glossarySession.peek()
        if !glossary.isEmpty {
            splitCmd["entities"] = glossary.map { $0.payload }
        }
        supervisor.send(splitCmd)

        // Keep microphone capture, Muffle, and the listening HUD running
        // continuously while advancing to the next message's session ID.
        sessionID = nextSession
        ordinaryDictationSession = nextSession
        takeLevelSession = nextSession
        rawTranscript = nil
        sttMs = nil
        let nextStart = Date()
        recordingStart = nextStart
        hud.model.resetLiveWordsForNextMessage(startedAt: nextStart)
        hud.model.inRecordingSendPendingCount = inFlightSendSegments.count
        sounds.play(.preStop)
        syncInRecordingSendMonitor()
        NSLog(
            "Velora: in-recording Send pressed — split %@ -> %@ (continuing recording)",
            finishedSession, nextSession)
    }

    private func enqueueSendDelivery(_ work: @escaping (@escaping () -> Void) -> Void) {
        sendDeliveryQueue.append(work)
        drainSendDeliveryQueue()
    }

    private func drainSendDeliveryQueue() {
        guard !deliveringSendSegment, !sendDeliveryQueue.isEmpty else { return }
        deliveringSendSegment = true
        let next = sendDeliveryQueue.removeFirst()
        next { [weak self] in
            guard let self else { return }
            self.deliveringSendSegment = false
            self.drainSendDeliveryQueue()
        }
    }

    private func handleInRecordingSendFinal(
        segment: InFlightSendSegment,
        text: String,
        raw: String,
        mode: String?,
        cleanupMs: Int?,
        cleanupApplied: Bool?,
        cleanupWallMs: Int?,
        totalMs: Int?,
        audio: String?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            ackFinalAudio(audio, session: segment.session)
            return
        }

        // Preserve History with the segment's own timing/STT stats.
        let savedRaw = rawTranscript
        let savedStt = sttMs
        let savedDuration = recordingDurationMs
        rawTranscript = segment.rawTranscript ?? raw
        sttMs = segment.sttMs
        recordingDurationMs = segment.durationMs
        recordHistory(
            text: text, raw: raw, context: segment.context, mode: mode,
            cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs, finalizationMs: totalMs, audio: audio)
        rawTranscript = savedRaw
        sttMs = savedStt
        recordingDurationMs = savedDuration
        ackFinalAudio(audio, session: segment.session)

        let autoSendDecision = AutoSendPolicy.decide(
            requested: true,
            deliveryMode: segment.deliveryMode,
            targetBundleID: segment.context?.bundleID,
            targetAppName: segment.context?.appName,
            blockedApps: config.autoSendBlockedApps,
            sendKey: config.autoSendKey,
            allowAutomaticInsertion: true,
            isVoiceCommand: false,
            textIsEmpty: false)

        enqueueSendDelivery { [weak self] done in
            guard let self else { done(); return }
            self.inserter.stageFinalOutput(
                text,
                restoringPreviousClipboard: segment.deliveryMode == .pasteAndRestore)
            guard Permissions.accessibilityGranted, TextInserter.canPostEvents,
                  TextInserter.deliveryAllowed(
                      targetBundleID: segment.context?.bundleID,
                      targetElement: nil)
            else {
                self.sounds.play(.error)
                if self.isRecording {
                    self.hud.model.flashInRecordingSend("Copied")
                }
                done()
                return
            }
            self.inserter.insert(
                text,
                targetBundleID: segment.context?.bundleID,
                mode: mode,
                expectedTargetElement: nil
            ) { [weak self] inserted in
                guard let self else { done(); return }
                guard inserted else {
                    self.sounds.play(.error)
                    if self.isRecording {
                        self.hud.model.flashInRecordingSend("Copied")
                    }
                    done()
                    return
                }
                self.inserter.restoreClipboardAfterSuccessfulDelivery()
                self.lastInsertion = (bundleID: segment.context?.bundleID, at: Date())
                NotificationCenter.default.post(name: .veloraDictationInserted, object: text)

                switch autoSendDecision {
                case .send(let sendKey):
                    let generationBeforeSettle = UserInputActivity.selectionSnapshot()
                    let settle = AutoSendPolicy.settleDelay(
                        targetBundleID: segment.context?.bundleID,
                        typingFallbackApps: self.config.typingFallbackApps)
                    DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
                        guard let self else { done(); return }
                        let safeToSend = UserInputActivity.selectionSnapshot() == generationBeforeSettle
                            && TextInserter.deliveryAllowed(
                                targetBundleID: segment.context?.bundleID,
                                targetElement: nil)
                        if safeToSend, self.inserter.pressKey(36, flags: sendKey.cgFlags) {
                            self.inserter.resetContinuationContext()
                            self.sounds.play(.stop)
                            if self.isRecording {
                                self.hud.model.flashInRecordingSend("Sent")
                            }
                        } else {
                            self.sounds.play(.stop)
                            if self.isRecording {
                                self.hud.model.flashInRecordingSend("Pasted")
                            }
                        }
                        done()
                    }
                case .blockedByApp, .skipped:
                    self.sounds.play(.stop)
                    if self.isRecording {
                        self.hud.model.flashInRecordingSend("Pasted")
                    }
                    done()
                }
            }
        }
    }

    private var isOrdinaryDictationEligibleForInRecordingSend: Bool {
        let recordingNow: Bool
        switch phase {
        case .starting, .recording:
            recordingNow = true
        default:
            recordingNow = false
        }
        return recordingNow
            && ordinaryDictationSession == sessionID
            && autoSendSession == nil
            && actionSession == nil
            && editSession == nil
            && streamSession == nil
            && externalRequest == nil
            && sessionIntent.delivery == .frontApp
            && sessionDeliveryPreference != .copyOnly
    }

    private func syncInRecordingSendMonitor() {
        let eligible = isOrdinaryDictationEligibleForInRecordingSend
        let holdMask: UInt64
        switch phase {
        case .starting(locked: false), .recording(locked: false):
            holdMask = activeRecordingHoldModifierMask
        default:
            holdMask = 0
        }
        onInRecordingSendStateChanged?(eligible, eligible ? holdMask : 0)
    }

    private func dictateAndSendHotkeyDown() {
        guard sublimeApplyID == nil else {
            showNotice(symbol: "hourglass", message: "Finishing edit")
            return
        }
        if sublimeCaptureID != nil {
            clearSublimeCapture()
        }
        if phase == .transcribing { resetIfStuckTranscribing() }
        let isAutoSendRecording = autoSendSession == sessionID && isRecording

        switch (config.hotkeyMode, phase) {
        case (.toggle, .idle):
            sendPrewarmIfNeeded()
            startRecording(locked: true, autoSend: true)
        case (.toggle, .starting) where isAutoSendRecording:
            cancel()
        case (.toggle, .recording) where isAutoSendRecording:
            stopAndTranscribe()
        case (.hold, .idle):
            hotkeyDownAt = Date()
            sendPrewarmIfNeeded()
            startRecording(locked: false, autoSend: true)
        case (.hold, .starting(locked: true)) where isAutoSendRecording:
            cancel()
        case (.hold, .recording(locked: true)) where isAutoSendRecording:
            stopAndTranscribe()
        default:
            break
        }
    }

    private func dictateAndSendHotkeyUp() {
        guard config.hotkeyMode == .hold, autoSendSession == sessionID else { return }
        let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
        if case .starting(locked: false) = phase {
            if heldFor >= Self.tapThreshold {
                stopAfterCaptureStarts = true
            } else {
                phase = .starting(locked: true)
            }
            return
        }
        guard case .recording(locked: false) = phase else { return }
        if heldFor >= Self.tapThreshold {
            stopAndTranscribe()
        } else {
            NSLog("Velora: dictate-and-send tap (%.0f ms) — recording locked on", heldFor * 1000)
            phase = .recording(locked: true)
        }
    }

    private func beginStreamSession(locked: Bool) {
        guard phase == .idle, sublimeCaptureID == nil else { return }
        // Read the live owner first; the activation observer can trail a newly
        // focused editor by one run-loop turn.
        let inputGeneration = UserInputActivity.snapshot()
        let selectionGeneration = UserInputActivity.selectionSnapshot()
        let app = NSWorkspace.shared.frontmostApplication
            ?? contextTracker.frontmost
        let nativeTarget = ScreenContext.streamTarget(of: app)
        let shouldCaptureKeystrokeTarget = nativeTarget == nil
            && app?.bundleIdentifier != SublimeTextSelectionBridge.bundleID
        let keystrokeTarget = shouldCaptureKeystrokeTarget
            ? ScreenContext.keystrokeStreamTarget(of: app)
            : nil
        let previewTarget = shouldCaptureKeystrokeTarget
            && keystrokeTarget == nil
            ? ScreenContext.streamPreviewTarget(of: app)
            : nil
        switch StreamTargetRouting.route(
            bundleID: app?.bundleIdentifier,
            nativeTargetAvailable: nativeTarget != nil,
            keystrokeTargetAvailable: keystrokeTarget != nil,
            previewTargetAvailable: previewTarget != nil
        ) {
        case .accessibility:
            guard let nativeTarget else { return }
            startStreamRecording(
                draft: StreamTypingSession(
                    target: nativeTarget,
                    inputGeneration: inputGeneration),
                app: app,
                locked: locked)
        case .sublime:
            guard let app else { return }
            beginSublimeStreamCapture(
                app: app,
                locked: locked,
                inputGeneration: inputGeneration,
                selectionGeneration: selectionGeneration)
        case .keystroke:
            guard let keystrokeTarget else { return }
            veloraLog(
                "Velora: stream target route=keystroke app="
                    + keystrokeTarget.bundleID)
            startStreamRecording(
                draft: KeystrokeStreamTypingSession(
                    target: keystrokeTarget,
                    inputGeneration: inputGeneration),
                app: app,
                locked: locked)
        case .preview:
            guard let previewTarget else { return }
            veloraLog(
                "Velora: stream target route=preview app="
                    + previewTarget.bundleID)
            let draft = StreamPreviewTypingSession(
                target: previewTarget,
                inputGeneration: inputGeneration
            ) { [weak self] text in
                if text.isEmpty {
                    self?.hud.model.liveConfirmed = ""
                    self?.hud.model.liveTentative = ""
                }
                self?.hud.model.liveTranscript = text
            }
            startStreamRecording(
                draft: draft,
                app: app,
                locked: locked,
                hudLabel: "Stream Preview",
                livePreview: true)
        case .unavailable:
            veloraLog(
                "Velora: stream target unavailable in "
                    + (app?.bundleIdentifier ?? "unknown"))
            showNotice(
                symbol: "text.cursor",
                message: "Stream Typing isn't available in this field")
        }
    }

    private func beginSublimeStreamCapture(
        app: NSRunningApplication,
        locked: Bool,
        inputGeneration: UInt64,
        selectionGeneration: UInt64
    ) {
        let captureID = UUID()
        sublimeCaptureID = captureID
        sublimeCaptureIntent = .streamTyping(locked: locked)
        sublimeCaptureReleasedBeforeStart = false
        sublimeQueue.async { [weak self] in
            let result = SublimeTextSelectionBridge.captureStream(of: app)
            DispatchQueue.main.async {
                guard let self, self.sublimeCaptureID == captureID else {
                    if case .success(let capture) = result {
                        DispatchQueue.global(qos: .utility).async {
                            _ = capture.token.cancel()
                        }
                    }
                    return
                }
                guard case .streamTyping(let captureLocksRecording) =
                        self.sublimeCaptureIntent else {
                    if case .success(let capture) = result {
                        DispatchQueue.global(qos: .utility).async {
                            _ = capture.token.cancel()
                        }
                    }
                    self.clearSublimeCapture()
                    return
                }
                let releasedBeforeStart =
                    self.sublimeCaptureReleasedBeforeStart
                self.clearSublimeCapture()
                guard self.phase == .idle,
                      selectionGeneration == UserInputActivity.selectionSnapshot(),
                      NSWorkspace.shared.frontmostApplication?
                          .processIdentifier == app.processIdentifier
                else {
                    if case .success(let capture) = result {
                        DispatchQueue.global(qos: .utility).async {
                            _ = capture.token.cancel()
                        }
                    }
                    return
                }
                switch result {
                case .success(let capture):
                    guard !releasedBeforeStart else {
                        DispatchQueue.global(qos: .utility).async {
                            _ = capture.token.cancel()
                        }
                        self.showNotice(
                            symbol: "text.cursor",
                            message: "Sublime Text timed out")
                        return
                    }
                    self.startStreamRecording(
                        draft: SublimeStreamTypingSession(
                            capture: capture,
                            inputGeneration: inputGeneration),
                        app: app,
                        locked: captureLocksRecording)
                case .failure(.multipleSelections):
                    self.showNotice(
                        symbol: "text.cursor",
                        message: "Use one cursor or selection for Stream")
                case .failure(.selectionTooLong):
                    self.showNotice(
                        symbol: "text.cursor",
                        message: "Select fewer than 8,000 characters for Stream")
                case .failure(.unsupportedView):
                    self.showNotice(
                        symbol: "text.cursor",
                        message: "Stream works in a Sublime document, not Find or Console")
                case .failure(.integrationNeedsRestart):
                    self.showNotice(
                        symbol: "arrow.clockwise",
                        message: "Restart Sublime Text once, then retry Stream")
                case .failure(.emptySelection),
                     .failure(.integrationUnavailable):
                    self.showNotice(
                        symbol: "text.cursor",
                        message: "Couldn't connect Stream to Sublime Text")
                }
            }
        }
    }

    private func startStreamRecording(
        draft: LiveStreamDraftSession,
        app: NSRunningApplication?,
        locked: Bool,
        hudLabel: String = "Stream",
        livePreview: Bool = false
    ) {
        let mode = ModeApplicationIndex.shared.modeName(
            forBundleID: app?.bundleIdentifier)
            ?? ModeCategory.displayName(forBundleID: app?.bundleIdentifier)
        guard startRecording(
            locked: locked,
            hudLabel: hudLabel,
            streamTyping: true,
            livePreview: livePreview,
            targetAppOverride: app)
        else {
            draft.cancel(completion: nil)
            return
        }
        streamSession = (session: sessionID, draft: draft, mode: mode)
        NSLog(
            "Velora: stream session started — liveTarget=owned app=%@",
            app?.bundleIdentifier ?? "unknown")
    }

    private func cancelStreamDraft(
        completion: ((StreamTypingSession.CancellationResult) -> Void)? = nil
    ) {
        guard let stream = streamSession else {
            completion?(.noDraft)
            return
        }
        streamSession = nil
        streamCancellation = stream
        stream.draft.cancel { [weak self, weak draft = stream.draft] result in
            guard let self, let draft,
                  self.streamCancellation?.draft === draft else { return }
            self.streamCancellation = nil
            completion?(result)
            if let final = self.deferredStreamFinal,
               final.session == stream.session {
                self.deferredStreamFinal = nil
                self.finishDeferredStreamFinal(final, after: result)
            }
        }
    }

    private func streamHotkeyDown() {
        if sublimeCaptureID != nil {
            cancel()
            return
        }
        if phase == .transcribing { resetIfStuckTranscribing() }
        let isStreamRecording = streamSession?.session == sessionID && isRecording

        switch (config.hotkeyMode, phase) {
        case (.toggle, .idle):
            beginStreamSession(locked: true)
        case (.toggle, .starting) where isStreamRecording:
            cancel()
        case (.toggle, .recording) where isStreamRecording:
            stopAndTranscribe()
        case (.hold, .idle):
            hotkeyDownAt = Date()
            beginStreamSession(locked: false)
        case (.hold, .starting(locked: true)) where isStreamRecording:
            cancel()
        case (.hold, .recording(locked: true)) where isStreamRecording:
            stopAndTranscribe()
        default:
            break
        }
    }

    private func streamHotkeyUp() {
        guard config.hotkeyMode == .hold else { return }
        if phase == .idle, sublimeCaptureID != nil {
            let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
            switch Self.delayedEditCaptureRelease(heldFor: heldFor) {
            case .lockRecording:
                sublimeCaptureIntent = .streamTyping(locked: true)
            case .cancel:
                sublimeCaptureReleasedBeforeStart = true
            }
            return
        }
        guard streamSession?.session == sessionID else { return }
        let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
        if case .starting(locked: false) = phase {
            if heldFor >= Self.tapThreshold {
                stopAfterCaptureStarts = true
            } else {
                phase = .starting(locked: true)
            }
            return
        }
        guard case .recording(locked: false) = phase else { return }
        if heldFor >= Self.tapThreshold {
            stopAndTranscribe()
        } else {
            NSLog("Velora: stream tap (%.0f ms) — recording locked on", heldFor * 1000)
            phase = .recording(locked: true)
        }
    }

    /// Action Mode hotkey: hold, speak a command, release. Shares the dictation
    /// hold/toggle semantics, and like Safe Voice Edit only ever starts from
    /// idle — it never interrupts a dictation that is already running.
    private func actionHotkeyDown() {
        if phase == .transcribing { resetIfStuckTranscribing() }
        let isActionRecording = actionSession == sessionID && isRecording

        switch (config.hotkeyMode, phase) {
        case (.toggle, .idle):
            beginActionSession(locked: true)
        case (.toggle, .starting) where isActionRecording:
            cancel()
        case (.toggle, .recording) where isActionRecording:
            stopAndTranscribe()
        case (.hold, .idle):
            hotkeyDownAt = Date()
            beginActionSession(locked: false)
        case (.hold, .starting(locked: true)) where isActionRecording:
            cancel()
        case (.hold, .recording(locked: true)) where isActionRecording:
            stopAndTranscribe()
        default:
            break
        }
    }

    private func actionHotkeyUp() {
        guard config.hotkeyMode == .hold, actionSession == sessionID else { return }
        let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
        if case .starting(locked: false) = phase {
            if heldFor >= Self.tapThreshold {
                stopAfterCaptureStarts = true
            } else {
                phase = .starting(locked: true)
            }
            return
        }
        guard case .recording(locked: false) = phase else { return }
        if heldFor >= Self.tapThreshold {
            stopAndTranscribe()
        } else {
            NSLog("Velora: action tap (%.0f ms) — recording locked on", heldFor * 1000)
            phase = .recording(locked: true)
        }
    }

    /// Starts recording a command. "Raw" mode: the planner needs the words as
    /// spoken — cleanup would rewrite the very names that identify a person or
    /// an app ("Himesh" → "Hi, mesh").
    private func beginActionSession(locked: Bool) {
        guard Permissions.accessibilityGranted, TextInserter.canPostEvents else {
            showError("Action Mode needs Accessibility permission")
            return
        }
        let origin = contextTracker.frontmost ?? NSWorkspace.shared.frontmostApplication
        guard startRecording(
            locked: locked, explicitMode: "Raw", hudLabel: "Action",
            contextPolicy: .action
        ) else {
            return
        }
        actionSession = sessionID
        actionOriginApp = origin
        actionScreenNames = []
        // The origin app's menu bar (≤0.5 s, off-main) is walked while the
        // user speaks, so the first planner turn reads it from the cache.
        if let origin, let bundleID = origin.bundleIdentifier {
            ActionMenuBarCache.shared.prewarm(
                pid: Int(origin.processIdentifier), bundleID: bundleID)
        }
        // Harvested while the user is still speaking: the walk is bounded but
        // not instant, and the hotkey path must not wait on Electron's AX tree.
        let harvestSession = sessionID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let names = ScreenContext.visibleNames(of: origin)
            DispatchQueue.main.async {
                guard let self, self.actionSession == harvestSession else { return }
                self.actionScreenNames = names
                NSLog("Velora: action screen names — %ld found", names.count)
            }
        }
        NSLog("Velora: action session started (from %@)",
              origin?.localizedName ?? "unknown")
    }

    /// Safe Voice Edit hotkey: same hold/toggle semantics as dictation, but
    /// only ever starts when idle with a selection — it never interrupts a
    /// dictation in progress.
    private func editHotkeyDown() {
        guard sublimeApplyID == nil else {
            showNotice(symbol: "hourglass", message: "Finishing edit")
            return
        }
        if sublimeCaptureID != nil {
            cancel()
            return
        }
        if phase == .transcribing { resetIfStuckTranscribing() }
        let isEditRecording = editSession?.session == sessionID && isRecording

        switch (config.hotkeyMode, phase) {
        case (.toggle, .idle):
            beginEditSession(locked: true)
        case (.toggle, .starting) where isEditRecording:
            cancel()
        case (.toggle, .recording) where isEditRecording:
            stopAndTranscribe()
        case (.hold, .idle):
            hotkeyDownAt = Date()
            beginEditSession(locked: false)
        case (.hold, .starting(locked: true)) where isEditRecording:
            cancel()
        case (.hold, .recording(locked: true)) where isEditRecording:
            stopAndTranscribe()
        default:
            break
        }
    }

    private func editHotkeyUp() {
        guard config.hotkeyMode == .hold else { return }
        if phase == .idle, sublimeCaptureID != nil {
            let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
            switch Self.delayedEditCaptureRelease(heldFor: heldFor) {
            case .lockRecording:
                sublimeCaptureIntent = .voiceEdit(locked: true)
            case .cancel:
                sublimeCaptureReleasedBeforeStart = true
            }
            return
        }
        if phase == .idle, clipboardCaptureInFlight {
            let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
            switch Self.delayedEditCaptureRelease(heldFor: heldFor) {
            case .lockRecording:
                clipboardCaptureIntent = .voiceEdit(locked: true)
            case .cancel:
                clipboardCaptureReleasedBeforeStart = true
            }
            return
        }
        guard editSession?.session == sessionID else { return }
        let heldFor = hotkeyDownAt.map { -$0.timeIntervalSinceNow } ?? 0
        if case .starting(locked: false) = phase {
            if heldFor >= Self.tapThreshold {
                stopAfterCaptureStarts = true
            } else {
                phase = .starting(locked: true)
            }
            return
        }
        guard case .recording(locked: false) = phase else { return }

        if heldFor >= Self.tapThreshold {
            stopAndTranscribe()
        } else {
            NSLog("Velora: edit tap (%.0f ms) — recording locked on", heldFor * 1000)
            phase = .recording(locked: true)
        }
    }

    func escapePressed() {
        // Esc is the universal abort. A running plan is driving other apps'
        // windows, so it is the thing the user most urgently wants stopped —
        // and it runs while `phase` is idle, so it must be checked first.
        if actionsStorage?.isRunning == true {
            actionsStorage?.cancel()
            NSLog("Velora: action cancelled by Esc")
            // Only swallow Esc while steps are actually running. While a plan is
            // merely being planned nothing is touching the machine, and Esc
            // still belongs to whatever else is on screen.
            if actionsStorage?.isExecuting == true { return }
        }
        if pendingEdit != nil {
            cancel()
            return
        }
        switch phase {
        case .starting, .recording, .transcribing, .editing:
            cancel()
        case .idle:
            if sublimeCaptureID != nil || sublimeApplyID != nil {
                cancel()
                return
            }
            // Dismiss a lingering error HUD.
            if case .error = hud.model.state {
                hud.transition(to: .hidden(.cancel))
                flushDeferredLearnedToastIfPossible()
            }
        }
    }
}

// MARK: - Mode switching (0.44)

/// What `startRecording` takes from the mode decision: the chip's words, the
/// badges, and the fields added to `start.context`.
struct ModeStartResult {
    var chipName: String?
    var siteName: String?
    var badges: HUDContextBadges
    var payload: [String: String]
}

extension DictationController {
    /// A take of ordinary dictation that can still change mode.
    fileprivate var isModeSwitchEligible: Bool {
        switch phase {
        case .starting, .recording: break
        default: return false
        }
        return ordinaryDictationSession == sessionID
            && actionSession == nil && editSession == nil && streamSession == nil
            && externalRequest == nil
    }

    fileprivate func wireModeSwitching() {
        hud.model.onChipTap = { [weak self] in self?.chipTapped() }
        hud.model.onStripPick = { [weak self] id in self?.stripPicked(id) }
        hud.model.onStripHover = { [weak self] over in self?.modeSwitch.stripHovered = over }
        hud.model.onRuleOffer = { [weak self] accepted in self?.answerRuleOffer(accepted) }
        hud.model.onPointerOverStandby = { [weak self] over in self?.pointerOverStandbyChanged(over) }
        // An app switch moves the chip by the app's rule. The page behind a
        // browser is read only once the pointer is on the pill (below), so
        // switching to Chrome costs no Apple Event.
        contextTracker.onActivate = { [weak self] app in
            if let window = self?.modeSwitch.retry, window.bundleID != app.bundleIdentifier {
                self?.endRetryWindow()
            }
            self?.refreshStandbyChip(readPage: false)
        }
        modesObserver = NotificationCenter.default.addObserver(
            forName: .veloraModesChanged, object: nil, queue: .main
        ) { [weak self] _ in
            ModeRuleStore.shared.reload()
            self?.syncClipboardWatcher()
            self?.refreshStandbyChip(readPage: false)
        }
        syncClipboardWatcher()
    }

    /// The pasteboard is watched only while some mode asks for the clipboard.
    fileprivate func syncClipboardWatcher() {
        clipboardWatcher.setRunning(ModeRuleStore.shared.modes.contains { $0.contextClipboard })
    }

    // MARK: Start of a take

    /// Resolves the mode this take gets, applies a pick made beforehand, and
    /// reads the context that mode asks for.
    fileprivate func beginModeSwitching(
        ordinary: Bool, bundleID: String?, entities: [ContextEntity], pageURL: URL?,
        targetApp: NSRunningApplication?, pick: String?
    ) -> ModeStartResult {
        let rules = ModeRuleStore.shared
        let slug = entities.first { $0.type == "site" }?.value
        let resolution = rules.resolve(
            bundleID: bundleID, siteSlug: slug, url: pageURL?.absoluteString)
        modeSwitch.endTake()
        modeSwitch.autoMode = resolution?.mode.name
        modeSwitch.autoSite = resolution?.source == .site
            ? ModeRules.siteDisplayName(url: pageURL?.absoluteString, slug: slug) : nil
        // A pick of the mode the app would get anyway is no pick.
        if ordinary, let pick, let choice = rules.choice(named: pick),
           choice.name.caseInsensitiveCompare(resolution?.mode.name ?? "") != .orderedSame {
            modeSwitch.override = choice.name
            modeSwitch.named = true
        }
        let effective = rules.choice(named: modeSwitch.override) ?? resolution?.mode
        let capture = ordinary
            ? DictationContextCapture.capture(
                mode: effective, pageURL: pageURL,
                selection: { ScreenContext.selectedText(of: targetApp)?.text },
                watcher: clipboardWatcher)
            : DictationContextCapture.Capture(url: pageURL?.absoluteString)
        var captured = capture.captured
        if bundleID != nil { captured.insert("app") }
        modeSwitch.captured = captured
        return ModeStartResult(
            chipName: effective?.name,
            siteName: modeSwitch.override == nil ? modeSwitch.autoSite : nil,
            badges: HUDContextBadges(
                captured: captured, app: effective?.contextActiveApp ?? true,
                selection: effective?.contextSelection ?? false,
                clipboard: effective?.contextClipboard ?? false),
            payload: capture.payload)
    }

    fileprivate func routedChipName(base: String) -> String {
        modeSwitch.routeFallback ? "Model fallback" : base + (modeSwitch.routeSuffix ?? "")
    }

    /// A new take owns the pill: the strip, the offer and the Retry window
    /// belong to the take before it.
    fileprivate func dismissModeSurfaces() {
        modeSwitch.stripClose?.cancel()
        modeSwitch.stripClose = nil
        modeSwitch.stripHovered = false
        hud.setStrip(nil)
        modeSwitch.retry = nil
        modeSwitch.offer = nil
    }

    /// The chip stops being a button once the take is on its way to the engine.
    fileprivate func lockModeChip() {
        modeSwitch.stripClose?.cancel()
        modeSwitch.stripClose = nil
        hud.setStrip(nil)
        if let context = hud.model.sessionContext, context.switchable {
            hud.model.sessionContext = context.with(switchable: false)
        }
    }

    // MARK: Strip

    fileprivate func scheduleStripClose(after seconds: TimeInterval) {
        modeSwitch.stripClose?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A pointer resting on the strip is still choosing.
            if self.modeSwitch.stripHovered {
                self.scheduleStripClose(after: 0.8)
                return
            }
            self.closeStrip()
        }
        modeSwitch.stripClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    fileprivate func closeStrip() {
        modeSwitch.stripClose?.cancel()
        modeSwitch.stripClose = nil
        modeSwitch.stripHovered = false
        hud.setStrip(nil)
        // A pill that was only up for the strip goes with it.
        if hud.model.state == .standby, !AppConfig.shared.hudAlwaysVisible {
            hud.transition(to: .hidden(.cancel))
        }
    }

    private func showChooseStrip(selected: String?, closeAfter seconds: TimeInterval) {
        hud.setStrip(HUDModeStrip(
            kind: .choose, modes: ModeRuleStore.shared.switchOrder, selectedName: selected))
        scheduleStripClose(after: seconds)
    }

    fileprivate func chipTapped() {
        if hud.model.strip != nil {
            closeStrip()
        } else if isModeSwitchEligible {
            showChooseStrip(selected: modeSwitch.effective, closeAfter: 4)
        } else if phase == .idle, let context = hud.model.standbyContext {
            showChooseStrip(selected: context.modeName, closeAfter: 4)
        }
    }

    fileprivate func stripPicked(_ id: String) {
        guard let choice = ModeRuleStore.shared.choice(named: id) else { return }
        if hud.model.strip?.kind == .retry {
            retryLast(inMode: choice.name)
        } else if isModeSwitchEligible {
            chooseMode(choice.name)
        } else if phase == .idle {
            // Picked on the idle pill: the next dictation takes it.
            let isAuto = choice.name.caseInsensitiveCompare(modeSwitch.autoMode ?? "") == .orderedSame
            modeSwitch.pendingPick = isAuto ? nil : choice.name
            refreshStandbyChip()
            showChooseStrip(selected: choice.name, closeAfter: 1.4)
        }
    }

    /// Switches this take's mode and lets the strip show it for a moment.
    fileprivate func chooseMode(_ name: String) {
        guard isModeSwitchEligible, let choice = ModeRuleStore.shared.choice(named: name) else { return }
        let isAuto = choice.name.caseInsensitiveCompare(modeSwitch.autoMode ?? "") == .orderedSame
        modeSwitch.override = isAuto ? nil : choice.name
        // Re-picking the app's own mode on a take nobody named changes nothing.
        modeSwitch.named = modeSwitch.named || !isAuto
        if let previous = hud.model.sessionContext {
            let site: String? = modeSwitch.override == nil ? modeSwitch.autoSite : nil
            hud.model.sessionContext = previous.with(
                modeName: routedChipName(base: choice.name), siteName: .some(site))
        }
        hud.model.contextBadges = HUDContextBadges(
            captured: modeSwitch.captured, app: choice.contextActiveApp,
            selection: choice.contextSelection, clipboard: choice.contextClipboard)
        showChooseStrip(selected: choice.name, closeAfter: 1.4)
    }

    // MARK: Idle pill

    fileprivate func pointerOverStandbyChanged(_ over: Bool) {
        if over {
            refreshStandbyChip()
            offerRetryOnHover()
        } else {
            closeRetryStripOnLeave()
        }
    }

    /// Hovering the pill within the Retry window opens "Retry in…". Keys never
    /// do: Tab and the digits stay the app's.
    fileprivate func offerRetryOnHover() {
        guard let window = modeSwitch.retry,
              UserInputActivity.selectionSnapshot() == window.inputBaseline
        else { return }
        // A field that had not shown the text yet (Chromium answers late) is
        // read once more here: still nothing typed or clicked since.
        if window.anchor == nil, let element = window.element {
            modeSwitch.retry?.anchor = Self.retryAnchor(in: element, inserted: window.inserted)
        }
        openRetryStrip()
    }

    fileprivate func closeRetryStripOnLeave() {
        if hud.model.strip?.kind == .retry { closeStrip() }
    }

    /// Points the idle pill's chip at the app in front and the mode it gets.
    fileprivate func refreshStandbyChip(readPage: Bool = true, rereadBrowser: Bool = true) {
        guard phase == .idle else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let app = contextTracker.frontmost
                ?? NSWorkspace.shared.frontmostApplication.flatMap({
                    $0.processIdentifier == me ? nil : $0 }),
              app.processIdentifier != me
        else { return }
        standbyRead += 1
        let token = standbyRead
        applyStandbyChip(app: app, url: nil)
        // A browser's page is read off the main thread, and again once its
        // Apple Event has had time to answer.
        guard readPage, ModeCategory.category(forBundleID: app.bundleIdentifier) == .browser
        else { return }
        contextQueue.async { [weak self] in
            let url = ScreenContext.pageURL(of: app, deep: false)
            DispatchQueue.main.async {
                guard let self, token == self.standbyRead, self.phase == .idle else { return }
                self.applyStandbyChip(app: app, url: url)
                if rereadBrowser, BrowserPage.usesAppleScript(app.bundleIdentifier) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        guard let self, token == self.standbyRead else { return }
                        self.refreshStandbyChip(rereadBrowser: false)
                    }
                }
            }
        }
    }

    private func applyStandbyChip(app: NSRunningApplication, url: URL?) {
        let rules = ModeRuleStore.shared
        let slug = ScreenContext.siteSlug(forHost: url?.host)
        let auto = rules.resolve(
            bundleID: app.bundleIdentifier, siteSlug: slug, url: url?.absoluteString)
        modeSwitch.autoMode = auto?.mode.name
        modeSwitch.autoSite = auto?.source == .site
            ? ModeRules.siteDisplayName(url: url?.absoluteString, slug: slug) : nil
        // A pick that no longer names a mode is dropped, not shown.
        if let pick = modeSwitch.pendingPick, rules.choice(named: pick) == nil {
            modeSwitch.pendingPick = nil
        }
        let shown = rules.choice(named: modeSwitch.pendingPick) ?? auto?.mode
        guard let shown else {
            hud.model.standbyContext = nil
            return
        }
        let site = modeSwitch.pendingPick == nil ? modeSwitch.autoSite : nil
        if let current = hud.model.standbyContext, current.appID == app.bundleIdentifier,
           current.modeName == shown.name, current.siteName == site {
            return
        }
        hud.model.standbyContext = HUDSessionContext(
            appIcon: app.icon, appID: app.bundleIdentifier, modeName: shown.name,
            siteName: site, switchable: true)
    }

    // MARK: After the insertion

    /// Called when text was verifiably inserted and nothing else was asked
    /// of it: counts a pick toward a rule, and opens the Retry window.
    fileprivate func noteVerifiedInsertion(
        text: String, session: String, context: AppContext?, mode: String?,
        pickedMode: String?, hasAudio: Bool
    ) {
        guard ordinaryDictationSession == session else { return }
        let rules = ModeRuleStore.shared
        modeSwitch.offer = nil
        // An app rule on a browser would send every site to that mode, so the
        // offer is for other apps only.
        if let pickedMode, let bundleID = context?.bundleID,
           ModeCategory.category(forBundleID: bundleID) != .browser,
           let choice = rules.choice(named: pickedMode), choice.stem != nil,
           ruleLedger.recordOverride(bundleID: bundleID, mode: choice.name) {
            modeSwitch.offer = RuleOffer(
                bundleID: bundleID, appName: context?.appName ?? bundleID, mode: choice.name)
        }
        let inserted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasAudio, !inserted.isEmpty, rules.modes.count > 1 else { return }
        // The field the text went into, read now, for the replacement later.
        let front = NSWorkspace.shared.frontmostApplication
        let element = front?.bundleIdentifier != nil
            && front?.bundleIdentifier == context?.bundleID
            ? ScreenContext.focusedElement(of: front) : nil
        modeSwitch.retry = RetryWindow(
            session: session, bundleID: context?.bundleID, appName: context?.appName,
            inserted: inserted, mode: mode ?? modeSwitch.effective,
            expires: now().addingTimeInterval(RetryWindow.duration),
            inputBaseline: UserInputActivity.selectionSnapshot(), element: element,
            anchor: element.flatMap { Self.retryAnchor(in: $0, inserted: inserted) })
        DispatchQueue.main.asyncAfter(deadline: .now() + RetryWindow.duration + 0.05) { [weak self] in
            self?.expireRetry(session: session)
        }
    }

    /// Where `inserted` sits in `element` right now. Only asked while no key
    /// or click has followed the insertion.
    private static func retryAnchor(in element: AXUIElement, inserted: String) -> NSRange? {
        InsertedSpan.anchor(
            fieldValue: ScreenContext.stringValue(of: element),
            caret: ScreenContext.selectedRange(of: element), inserted: inserted)
    }

    private func expireRetry(session: String) {
        guard modeSwitch.retry?.session == session else { return }
        endRetryWindow()
    }

    /// Ends the window now and takes its strip down.
    fileprivate func endRetryWindow() {
        guard modeSwitch.retry != nil else { return }
        modeSwitch.retry = nil
        if hud.model.strip?.kind == .retry { closeStrip() }
    }

    /// Opens "Retry in…" on the pill.
    private func openRetryStrip() {
        guard phase == .idle, let window = modeSwitch.retry, window.isOpen(at: now()),
              hud.canShow, hud.model.strip == nil,
              RetryWindow.canCarryStrip(over: hud.model.state)
        else { return }
        // Hidden or still showing "Inserted": the pill comes up to carry the strip.
        if hud.model.state != .standby {
            hud.transition(to: .standby)
        }
        guard hud.model.state == .standby else { return }
        hud.setStrip(HUDModeStrip(
            kind: .retry, modes: ModeRuleStore.shared.switchOrder, selectedName: window.mode))
    }

    /// Runs the take that was just inserted again in another mode.
    fileprivate func retryLast(inMode name: String) {
        guard phase == .idle, let window = modeSwitch.retry, window.isOpen(at: now()),
              modeSwitch.pendingRetry == nil, supervisor.isReady
        else { return }
        #if !VELORA_DISTRIBUTION
        selftestRetryRequested?(name)
        #endif
        closeStrip()
        guard let record = history.recent(limit: 1).first, record.sessionID == window.session,
              let audio = record.audioPath,
              let audioURL = AppConfig.archivedAudioURL(name: audio),
              FileManager.default.fileExists(atPath: audioURL.path)
        else {
            showNotice(symbol: "exclamationmark.triangle", message: "Audio wasn't saved. Can't retry")
            return
        }
        modeSwitch.pendingRetry = PendingRetry(historyID: record.id, window: window, mode: name)
        modeSwitch.retry = nil
        // Whatever the old text taught the learning loop is not the user's edit.
        consumePendingLearning()
        let requestID = UUID().uuidString
        if StorageRetention.shared.isConfigured {
            StorageRetention.shared.protectClip(audio, owner: requestID)
        }
        var cmd: [String: Any] = [
            "cmd": "reprocess", "audio": audio, "id": record.id, "mode": name,
            "request_id": requestID,
        ]
        if let bundleID = record.targetBundleID { cmd["bundle_id"] = bundleID }
        if let appName = record.targetAppName { cmd["app_name"] = appName }
        supervisor.send(cmd)
        showNotice(symbol: "arrow.triangle.2.circlepath", message: "Retrying in \(name)…")
    }

    /// The retried text replaces the inserted text only where it went in and
    /// only while that range still holds exactly it; otherwise it is copied
    /// and the notice says so. A result with no words changes nothing.
    fileprivate func applyRetryResult(
        id: Int64, raw: String, text: String, mode: String?,
        sttMs: Int, cleanupMs: Int, cleanupApplied: Bool, cleanupWallMs: Int?
    ) {
        guard let pending = modeSwitch.pendingRetry, pending.historyID == id else { return }
        modeSwitch.pendingRetry = nil
        // Nothing came back: History keeps the transcript it has.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showNotice(symbol: "exclamationmark.triangle", message: "Retry returned nothing")
            return
        }
        history.updateAfterReprocess(
            id: id, raw: raw, final: text, mode: mode ?? pending.mode,
            sttMs: sttMs, cleanupMs: cleanupMs, cleanupApplied: cleanupApplied,
            cleanupWallMs: cleanupWallMs)
        let window = pending.window
        let copied = {
            self.inserter.copyToClipboard(text)
            self.showNotice(
                symbol: "doc.on.clipboard.fill", message: "Retried in \(pending.mode). Copied")
        }
        let front = NSWorkspace.shared.frontmostApplication
        guard Permissions.accessibilityGranted, TextInserter.canPostEvents, !secureInputActive(),
              let bundleID = window.bundleID, front?.bundleIdentifier == bundleID,
              let element = window.element, let focused = ScreenContext.focusedElement(of: front)
        else {
            copied()
            return
        }
        let verdict = InsertedSpan.verdict(
            targetBundleID: bundleID, frontBundleID: front?.bundleIdentifier,
            sameField: CFEqual(element, focused),
            fieldValue: ScreenContext.stringValue(of: focused), inserted: window.inserted,
            anchor: window.anchor)
        guard case .replace(let range) = verdict, InsertedSpan.select(range, in: element) else {
            copied()
            return
        }
        // Still exactly the inserted text, selected, in the same field: also
        // true again at the instant of the paste.
        let selectionHolds = { () -> Bool in
            let latest = NSWorkspace.shared.frontmostApplication
            guard latest?.bundleIdentifier == bundleID,
                  let selected = ScreenContext.selectedText(of: latest)
            else { return false }
            return selected.text == window.inserted && CFEqual(selected.element, element)
        }
        ScreenContext.settle(until: selectionHolds) { [weak self] selected in
            guard let self else { return }
            guard selected else {
                copied()
                return
            }
            self.inserter.copyToClipboard(text)
            if self.inserter.insertViaPasteboard(
                text, targetBundleID: bundleID, targetElement: element,
                additionalDeliveryCheck: selectionHolds) {
                self.inserter.restoreClipboardAfterSuccessfulDelivery()
                self.showNotice(
                    symbol: "arrow.triangle.2.circlepath",
                    message: "Replaced with the \(pending.mode) version")
            } else {
                self.showNotice(
                    symbol: "doc.on.clipboard.fill", message: "Retried in \(pending.mode). Copied")
            }
        }
    }

    // MARK: Rule offer

    fileprivate func presentRuleOfferIfDue() {
        guard let offer = modeSwitch.offer, phase == .idle, hud.model.state.isAvailable else { return }
        hud.transition(to: .ruleOffer(
            mode: offer.mode, appName: offer.appName, bundleID: offer.bundleID))
        // No answer is not a no: the offer just goes away. Only its two
        // buttons answer; no key is taken.
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.modeSwitch.offer == offer,
                  case .ruleOffer = self.hud.model.state else { return }
            self.modeSwitch.offer = nil
            self.hud.transition(to: .hidden(.success))
        }
    }

    fileprivate func answerRuleOffer(_ accepted: Bool) {
        guard let offer = modeSwitch.offer, case .ruleOffer = hud.model.state else { return }
        modeSwitch.offer = nil
        guard accepted else {
            ruleLedger.recordDeclined(bundleID: offer.bundleID, mode: offer.mode)
            hud.transition(to: .hidden(.success))
            return
        }
        guard ModeRuleWriter.assign(
            bundleID: offer.bundleID, toMode: offer.mode, in: AppConfig.modesDirectory)
        else {
            // A mode file that isn't ours to rewrite is left exactly as it was.
            hud.transition(to: .hidden(.success))
            return
        }
        ruleLedger.recordAccepted(bundleID: offer.bundleID)
        supervisor.send(["cmd": "reload_config"])
        NotificationCenter.default.post(name: .veloraModesChanged, object: nil)
        showNotice(symbol: "checkmark.circle.fill", message: "\(offer.mode) in \(offer.appName) from now on")
    }
}

#if !VELORA_DISTRIBUTION
extension DictationController {
    /// Selftest seams: a Retry window as an insertion would leave one, the
    /// pointer entering and leaving the pill (without the page read a real
    /// hover starts), and a view of what is left.
    func selftestArmRetry(_ window: RetryWindow) { modeSwitch.retry = window }
    var selftestRetry: RetryWindow? { modeSwitch.retry }
    func selftestHover(_ over: Bool) {
        if over { offerRetryOnHover() } else { closeRetryStripOnLeave() }
    }
}
#endif
