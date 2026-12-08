import AppKit
import Combine
import EventKit
import Foundation

final class MeetingCoordinator: ObservableObject {
    enum RecordingEndOutcome: Equatable {
        case saved
        case discarded
        case failed
    }

    static let consentDescription =
        "Records your mic and Mac audio locally. Make sure everyone knows."

    /// The one name for a recording's sources, in the Meetings pane, the
    /// HUD and VoiceOver: "Mic + Mac audio", or "Mic only" when Mac audio
    /// could not start.
    static func sourcesLabel(systemAudio: Bool) -> String {
        systemAudio ? "Mic + Mac audio" : "Mic only"
    }

    enum State: Equatable {
        case idle
        /// A detected call is waiting for explicit per-meeting consent. This is
        /// presented by the existing HUD, never a focus-stealing NSAlert.
        case suggesting(title: String, sourceApp: String?)
        case preparing(title: String)
        case recording(
            id: String, title: String, startedAt: Date,
            systemAudio: Bool, endDetected: Bool)

        var isRecording: Bool {
            if case .recording = self { return true }
            return false
        }

        var isActive: Bool {
            switch self {
            case .preparing, .recording: return true
            case .idle, .suggesting: return false
            }
        }
    }

    private let config = AppConfig.shared
    private let capture = MeetingAudioCapture()
    let livePreview: MeetingLivePreview
    private let detector: MeetingDetector
    private let store: MeetingStore
    private let processor: MeetingProcessor
    private let sounds: SoundPlayer
    private let foregroundBusy: () -> Bool
    private var pendingCandidate: MeetingCandidate?
    private var pendingMetadata: (source: String?, calendarID: String?)?
    private var pendingMeetingID: String?
    private var finishingMeetingID: String?
    private var discardingMeetingID: String?
    private var finishCallbacks: [() -> Void] = []
    /// The one alert capable of starting a new capture. Other informational
    /// alerts may close naturally, but this token is revoked during teardown.
    private var consentToken: UUID?
    private var endWatch = MeetingEndWatch()
    private var discardConfirmToken: UUID?
    /// True once this recording's scoped call was confirmed by microphone
    /// activity. A native app mic can authorize automatic stop; a browser mic
    /// only changes the presence signal from stale titles to bundle activity,
    /// and its eventual absence still asks.
    private var recordingMicEvidence = false
    /// Binds the watch to the call it was armed for. Presence from an
    /// unrelated source (another app's call, a website on the mic) must not
    /// sustain the watch or arm auto-stop.
    private var watchScope: MeetingWatchScope = .unknown
    private var terminating = false

    @Published private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            if !state.isRecording {
                microphoneSilent = false
                silenceAlert = MeetingSilenceAlert()
                silencePrompt = false
                deadAirTimer?.invalidate()
                deadAirTimer = nil
            }
            onStateChange?(state)
        }
    }
    /// True while the end question on screen was raised by silence on both
    /// tracks of a manual recording, not by its call ending. Set before
    /// `state`, so `onStateChange` observers read the reason with it.
    @Published private(set) var silencePrompt = false
    /// Quiet seconds on both tracks before a manual recording asks whether
    /// it is over. Selftests shorten it.
    var deadAirPromptSeconds = MeetingDeadAirWatch.defaultSilenceSeconds
    private let deadAir = MeetingDeadAirWatch()
    private var deadAirTimer: Timer?
    /// True while the current recording's microphone delivers only exact
    /// zeros: the meeting still records, but "Me" will have no lines.
    @Published private(set) var microphoneSilent = false
    private var silenceAlert = MeetingSilenceAlert()
    var onStateChange: ((State) -> Void)?
    var onRecordingEnded: ((RecordingEndOutcome) -> Void)?
    /// Visible countdown duration (seconds) before a detected browser/uncertain
    /// meeting end automatically stops, saves, and generates notes unless the
    /// user clicks "Keep Recording" or the call resumes.
    static let autoCloseCountdownSeconds = 15
    private var endCountdownTimer: Timer?
    private var endCountdownRemaining: Int?

    /// Fires on main when the visible meeting-end auto-close countdown ticks
    /// (`15…1`) or clears (`nil`).
    var onEndCountdownChange: ((Int?) -> Void)?
    /// Live mic and system audio peaks (0…1) for the meeting HUD dual waveform.
    var onAudioLevels: ((Float?, Float?) -> Void)?
    /// Fires when the recording's microphone goes silent (true) or delivers
    /// sound again (false), after `state` already shows the recording.
    var onMicrophoneSilence: ((Bool) -> Void)?

    init(
        store: MeetingStore,
        processor: MeetingProcessor,
        sounds: SoundPlayer,
        foregroundBusy: @escaping () -> Bool
    ) {
        self.store = store
        self.processor = processor
        self.sounds = sounds
        self.foregroundBusy = foregroundBusy
        let livePreview = MeetingLivePreview(store: store,
            engineReady: { [weak processor] in processor?.liveEngineReady ?? false },
            send: { [weak processor] in processor?.sendLiveMessage($0) })
        self.livePreview = livePreview
        processor.onLiveEvent = { [weak livePreview] in livePreview?.handle($0) }
        processor.onLiveEngineState = { [weak livePreview] in livePreview?.handleEngineState($0) }
        detector = MeetingDetector(
            calendarEnabled: { AppConfig.shared.meetingCalendar },
            suggestionsEnabled: { AppConfig.shared.meetingSuggestions })
        detector.onCandidate = { [weak self] candidate in self?.suggest(candidate) }
        detector.onActivity = { [weak self] presences in self?.handleActivity(presences) }
        capture.onSystemAudioFailure = { [weak self] message in
            self?.systemAudioDidFail(message)
        }
        capture.onSystemAudioStatus = { [weak self] status in
            self?.systemAudioStatusDidChange(status)
        }
        capture.onMicrophoneFailure = { [weak self] message in
            self?.microphoneDidFail(message)
        }
        capture.onMicrophoneSilenceChange = { [weak self] change in
            self?.microphoneSilenceDidChange(change)
        }
        capture.onAudioLevels = { [weak self, deadAir] mic, system in
            // Capture queues, many times a second; each call carries one track.
            deadAir.observe(peak: mic ?? system)
            self?.onAudioLevels?(mic, system)
        }
    }

    func start() {
        guard !terminating else { return }
        // Crash checkpoints the store's launch recovery did not consume
        // belong to captures with no surviving row; name them in the log
        // rather than silently sweeping a resumable recording.
        let pendingResume = MeetingResumeSidecarStore.pendingSidecars(
            in: AppConfig.meetingsDirectory)
        if !pendingResume.isEmpty {
            veloraLog(
                "Velora: \(pendingResume.count) interrupted meeting "
                + "checkpoint(s) pending resume reconciliation")
        }
        store.pruneAudio(olderThanDays: config.meetingAudioRetentionDays)
        // First launch must stay focused on permissions/onboarding, and a
        // suggestion is useless until capture can actually use the mic.
        guard config.onboardingComplete, Permissions.microphoneGranted else { return }
        detector.start()
    }

    func stop() {
        detector.stop()
    }

    func startManual() {
        guard !terminating, state == .idle else { return }
        let field = NSTextField(string: "Meeting")
        field.placeholderString = "Meeting title"
        field.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        let alert = consentAlert(title: "Record a meeting?")
        alert.accessoryView = field
        state = .preparing(title: "Waiting for confirmation…")
        consentToken = VisibleAlert.present(alert) { [weak self, field] response in
            guard let self, self.consentToken != nil else { return }
            self.consentToken = nil
            guard !self.terminating, case .preparing = self.state else { return }
            self.state = .idle
            guard response == .alertFirstButtonReturn else { return }
            let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.beginCapture(
                title: title.isEmpty ? "Meeting" : title,
                source: nil,
                calendarID: nil,
                channel: .unknown)
        }
    }

    func stopRecording() {
        stopRecording(reason: .user)
    }

    /// Ends the active recording for `reason`. A user stop (`.user`) always
    /// wins immediately — it never waits for an end-detection hold.
    func stopRecording(reason: MeetingEndReason) {
        if reason == .user { _ = endWatch.confirmUserStop() }
        finishActiveRecording(enqueue: true, reason: reason, completion: nil)
    }

    /// Finalizes an active recording before app teardown. Graceful quit must
    /// never take the same path as an explicit discard. A capture still in its
    /// permission/preparation phase has no user audio and is removed cleanly.
    /// True while termination is genuinely waiting on meeting work — the
    /// AppDelegate watchdog extends its deadline instead of cutting a
    /// mid-flight recording finalize (pending CAF writes must be flushed).
    var terminationWorkInFlight: Bool {
        finishingMeetingID != nil || discardingMeetingID != nil
            || state.isRecording || capture.isCapturing
    }

    /// Includes device negotiation/teardown after the visible state has
    /// already reported a startup failure. This is the foreground exclusion
    /// truth used by dictation.
    var foregroundCaptureActive: Bool {
        state.isActive || capture.isCapturing
    }

    func finishForTermination(completion: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        terminating = true
        detector.stop()
        if let token = discardConfirmToken {
            discardConfirmToken = nil
            VisibleAlert.dismiss(token)
        }
        if let token = consentToken {
            // Clear state before dismiss: VisibleAlert completes synchronously,
            // and its callback must observe that approval has been revoked.
            consentToken = nil
            state = .idle
            VisibleAlert.dismiss(token)
            completion()
            return
        }
        if case .suggesting = state {
            pendingCandidate = nil
            state = .idle
            completion()
            return
        }
        if finishingMeetingID != nil {
            veloraLog("Velora: termination waiting on meeting finish")
            finishCallbacks.append(completion)
            return
        }
        if discardingMeetingID != nil {
            veloraLog("Velora: termination waiting on meeting discard")
            finishCallbacks.append(completion)
            return
        }
        if state.isRecording {
            veloraLog("Velora: termination finalizing active meeting recording")
            finishActiveRecording(
                enqueue: false, reason: .appTermination, completion: completion)
            return
        }
        guard capture.isCapturing else { completion(); return }
        veloraLog("Velora: termination stopping pending meeting capture")
        let pendingID = pendingMeetingID
        capture.stop(cancelled: true) { [weak self] _ in
            guard let self else { completion(); return }
            if let pendingID { Self.deleteAbandoned(meetingID: pendingID, in: self.store) }
            self.pendingMeetingID = nil
            self.pendingMetadata = nil
            self.state = .idle
            completion()
        }
    }

    private func finishActiveRecording(
        enqueue: Bool,
        reason: MeetingEndReason = .user,
        completion: (() -> Void)?
    ) {
        guard case .recording(let id, let title, _, _, _) = state else {
            completion?()
            return
        }
        capture.noteEndReason(reason)
        store.setEndReason(meetingID: id, reason: reason)
        settleEndWatch()
        if let completion { finishCallbacks.append(completion) }
        finishingMeetingID = id
        sounds.play(.stop)
        state = .preparing(title: "Saving \(title)…")
        capture.stop(cancelled: false) { [weak self] files in
            guard let self else { return }
            let finalize: ([MeetingLivePassage]?) -> Void = { [weak self] promotedPassages in
                guard let self else { return }
                let metadata = self.pendingMetadata
                self.pendingMetadata = nil
                self.pendingMeetingID = nil
                self.finishingMeetingID = nil
                defer {
                    let callbacks = self.finishCallbacks
                    self.finishCallbacks.removeAll()
                    callbacks.forEach { $0() }
                }
                guard let files else {
                    veloraLog("Velora: meeting \(id) recording could not be finalized")
                    self.store.markFailed(
                        meetingID: id, error: "Recording could not be finalized")
                    NotificationCenter.default.post(name: .veloraMeetingsChanged, object: nil)
                    self.onRecordingEnded?(.failed)
                    self.state = .idle
                    return
                }
                let record = MeetingRecord(
                    id: id, title: title,
                    startedAt: files.startedAt, endedAt: files.endedAt,
                    sourceApp: metadata?.source,
                    calendarEventID: metadata?.calendarID,
                    status: .processing,
                    micPath: files.micRelativePath,
                    systemPath: files.systemRelativePath,
                    endReason: reason)
                self.store.insertProcessing(record)
                if let promotedPassages, !promotedPassages.isEmpty, enqueue && !self.terminating {
                    Self.commitPromotedPassages(promotedPassages, meetingID: id, in: self.store)
                    self.store.markProcessing(meetingID: id, notesPending: true)
                    veloraLog(
                        "Velora: meeting \(id) promoted \(promotedPassages.count) live "
                        + "rolling segment(s) — jumping straight to notes")
                }
                veloraLog(
                    "Velora: meeting \(id) recording stopped after "
                    + "\(Int(files.endedAt.timeIntervalSince(files.startedAt))) s "
                    + "(computer audio: \(files.systemRelativePath == nil ? "no" : "yes"))")
                NotificationCenter.default.post(name: .veloraMeetingsChanged, object: nil)
                // A manual stop can already be finalizing when Quit arrives. Keep
                // the durable processing row, but let next launch resume it rather
                // than starting fresh engine work during teardown.
                if enqueue && !self.terminating { self.processor.enqueue(meetingID: id) }
                self.onRecordingEnded?(.saved)
                self.state = .idle
            }
            if enqueue && !self.terminating {
                self.livePreview.finishAndPromoteIfComplete(completion: finalize)
            } else {
                self.livePreview.stopAndDrain { finalize(nil) }
            }
        }
    }

    func cancelRecording() {
        guard case .recording(let meetingID, _, _, _, _) = state,
              discardConfirmToken == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard this meeting recording?"
        alert.informativeText = "The temporary mic and Mac audio files will be deleted. No meeting will be saved."
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Keep Recording")
        // Owned token: if the recording stops through another path first,
        // settleEndWatch withdraws this destructive question instead of
        // leaving it stranded over an already-saved meeting.
        discardConfirmToken = VisibleAlert.present(alert) { [weak self] response in
            guard let self else { return }
            self.discardConfirmToken = nil
            guard response == .alertFirstButtonReturn,
                  case .recording(let currentID, _, _, _, _) = self.state,
                  currentID == meetingID
            else { return }
            self.discardActiveCapture()
        }
    }

    func requestCalendarAccess(_ completion: @escaping (Bool) -> Void) {
        detector.requestCalendarAccess(completion)
    }

    func pruneAudio() {
        store.pruneAudio(olderThanDays: config.meetingAudioRetentionDays)
    }

    var calendarAuthorization: EKAuthorizationStatus {
        MeetingDetector.calendarAuthorization
    }

    private func suggest(_ candidate: MeetingCandidate) {
        guard !terminating, config.meetingSuggestions else { return }
        guard state == .idle, !foregroundBusy() else {
            // The detector marks a candidate delivered before invoking us. If
            // the shared foreground/HUD is busy, release that debounce so the
            // same still-live call retries on the next five-second poll.
            detector.resetSuggestionDebounce()
            return
        }
        pendingCandidate = candidate
        state = .suggesting(title: candidate.title, sourceApp: candidate.sourceApp)
        veloraLog(
            "Velora: meeting suggestion shown in HUD "
            + "source=\(candidate.sourceApp ?? "unknown") "
            + "confidence=\(candidate.confidence) mic=\(candidate.micBacked ? "yes" : "no") "
            + "calendar=\(candidate.calendarEventID == nil ? "no" : "yes")")
        // Watch while the question is up so a huddle that ends unanswered
        // withdraws its own stale prompt. Seeded as confirmed: the candidate
        // poll was the evidence.
        if candidate.callConfirmed {
            watchScope = .forChannel(candidate.channel)
            // An unanswered prompt should withdraw promptly. The longer
            // browser streak is reserved for an actual recording, where a
            // long mute must not look like a definitive end.
            endWatch = MeetingEndWatch(
                threshold: min(4, watchScope.endThreshold), confirmed: true)
            detector.setEndWatch(true)
        }
    }

    func acceptSuggestion() {
        guard !terminating, case .suggesting = state,
              let candidate = pendingCandidate else { return }
        settleEndWatch()
        state = .preparing(title: "Checking call…")
        detector.revalidate(candidate) { [weak self] current in
            guard let self, !self.terminating,
                  self.pendingCandidate?.key == candidate.key,
                  self.state == .preparing(title: "Checking call…") else { return }
            guard let current else {
                self.pendingCandidate = nil
                self.detector.resetSuggestionDebounce()
                self.state = .preparing(title: "Call no longer detected")
                veloraLog("Velora: meeting suggestion was stale at consent — recording not started")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self,
                          self.state == .preparing(title: "Call no longer detected") else {
                        return
                    }
                    self.state = .idle
                }
                return
            }
            self.pendingCandidate = nil
            veloraLog("Velora: meeting suggestion accepted in HUD after live re-check")
            self.beginCapture(
                title: current.title, source: current.sourceApp,
                calendarID: current.calendarEventID,
                channel: current.channel,
                callConfirmed: current.callConfirmed,
                micBacked: current.micBacked,
                foregroundAlreadyOwned: true)
        }
    }

    func declineSuggestion() {
        dismissSuggestion(reason: "dismissed in HUD")
    }

    /// A suggestion owns no microphone and must never block an explicit
    /// dictation. AppDelegate calls this at the start boundary so the shared
    /// HUD cannot remain logically stuck after dictation replaces it.
    func yieldSuggestionToForegroundOperation() {
        dismissSuggestion(reason: "yielded to foreground recording", rearm: true)
    }

    private func dismissSuggestion(reason: String, rearm: Bool = false) {
        guard case .suggesting = state else { return }
        pendingCandidate = nil
        settleEndWatch()
        // Yield happens before dictation preflight. If that preflight fails,
        // the still-live call must be eligible for another prompt; an explicit
        // user dismissal intentionally keeps the detector's episode debounce.
        if rearm { detector.resetSuggestionDebounce() }
        state = .idle
        veloraLog("Velora: meeting suggestion \(reason)")
    }

    private func handleActivity(_ presences: [MeetingPresence]) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !terminating else { return }
        // Presence only counts when it belongs to the call this watch was
        // armed for; an unrelated call or a website on the mic is neither
        // "the meeting continues" nor "the meeting ended".
        let relevant = presences.filter(watchScope.matches)
        // Once the microphone has confirmed this recording, only attributable
        // microphone presence may sustain it. A stale Meet/Zoom title can stay
        // open on a post-call screen and must not pin recording forever.
        let present = recordingMicEvidence
            ? relevant.contains(where: \.micBacked)
            : !relevant.isEmpty
        if state.isRecording,
           relevant.contains(where: watchScope.mayLatchMicEvidence) {
            recordingMicEvidence = true
        }
        // The destructive confirmation freezes observation entirely: an end
        // event consumed now could neither prompt nor ever re-fire (the call
        // is gone and cannot re-confirm the watch).
        guard discardConfirmToken == nil else { return }
        switch state {
        case .suggesting:
            if case .ended = endWatch.observe(present: present) {
                // The call ended before the user answered the record prompt.
                dismissSuggestion(reason: "ended before consent")
            }
        case .recording(
            let id, let title, let startedAt, let systemAudio, let endDetected
        ):
            // A different mic-backed call matters only once the bound call
            // is missing (holding, or already asking): then it is a call
            // switch to rebind to, not unrelated noise to sustain the watch.
            let otherCall = present ? nil : presences.first {
                $0.micBacked && !watchScope.matches($0)
                    && MeetingWatchScope.callKey(for: $0) != nil
            }
            if endDetected {
                // Silence raised this question: a call title or presence
                // says nothing about sound. Sound or the user withdraws it.
                if silencePrompt { return }
                if present {
                    // The call is back (rejoined, or a flaky poll) — withdraw
                    // the HUD countdown rather than let it stop a live meeting.
                    cancelEndCountdown()
                    _ = endWatch.observe(presence: .present(
                        callID: relevant.first
                            .flatMap(MeetingWatchScope.callKey(for:))))
                    state = .recording(
                        id: id, title: title, startedAt: startedAt,
                        systemAudio: systemAudio, endDetected: false)
                } else if let otherCall {
                    cancelEndCountdown()
                    rebindWatch(to: otherCall)
                    state = .recording(
                        id: id, title: title, startedAt: startedAt,
                        systemAudio: systemAudio, endDetected: false)
                }
                return
            }
            let observation: MeetingEndWatch.PresenceObservation
            if present {
                observation = .present(callID: relevant.first
                    .flatMap(MeetingWatchScope.callKey(for:)))
            } else if endWatch.isHoldingEnd, let otherCall {
                observation = .differentCall(
                    callID: MeetingWatchScope.callKey(for: otherCall))
            } else {
                observation = .absent
            }
            switch endWatch.observe(presence: observation) {
            case .ended:
                meetingLikelyEnded()
            case .callSwitched:
                if let otherCall { rebindScope(to: otherCall) }
            case .none, .holding, .holdCancelled:
                break
            }
        case .idle, .preparing:
            break
        }
    }

    private func meetingLikelyEnded() {
        guard case .recording(
            let id, let title, let startedAt, let systemAudio, false
        ) = state,
              discardConfirmToken == nil else { return }
        let behavior = MeetingPolicy.shared.endBehavior
        guard behavior != .never else { return }
        // A preference can make this more cautious, never turn a browser or
        // manual recording into attributable evidence for automatic stopping.
        if MeetingPolicy.automaticallyFinishes(
            behavior: behavior, microphoneEvidence: recordingMicEvidence, scope: watchScope) {
            veloraLog("Velora: native call released its microphone — stopping and creating notes")
            stopRecording(reason: .mic)
            return
        }
        veloraLog("Velora: meeting end detected — starting \(Self.autoCloseCountdownSeconds)s auto-close countdown in HUD")
        state = .recording(
            id: id, title: title, startedAt: startedAt,
            systemAudio: systemAudio, endDetected: true)
        startEndCountdown()
    }

    private func startEndCountdown() {
        cancelEndCountdown()
        var remaining = Self.autoCloseCountdownSeconds
        endCountdownRemaining = remaining
        onEndCountdownChange?(remaining)
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard case .recording(_, _, _, _, true) = self.state,
                  self.discardConfirmToken == nil else {
                self.cancelEndCountdown()
                return
            }
            remaining -= 1
            if remaining <= 0 {
                self.cancelEndCountdown()
                veloraLog("Velora: meeting auto-close countdown elapsed — stopping and creating notes")
                self.stopRecording(reason: .mic)
            } else {
                self.endCountdownRemaining = remaining
                self.onEndCountdownChange?(remaining)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        endCountdownTimer = timer
    }

    private func cancelEndCountdown() {
        endCountdownTimer?.invalidate()
        endCountdownTimer = nil
        if endCountdownRemaining != nil {
            endCountdownRemaining = nil
            onEndCountdownChange?(nil)
        }
    }

    private func startDeadAirWatch() {
        deadAirTimer?.invalidate()
        deadAir.restart()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            self?.checkDeadAir()
        }
        RunLoop.main.add(timer, forMode: .common)
        deadAirTimer = timer
    }

    /// A manual recording (no call bound to the watch) that has heard
    /// nothing on either track for `deadAirPromptSeconds` asks in the HUD
    /// whether to stop and create notes. It only asks: no countdown, so
    /// nothing stops without an answer. Sound coming back withdraws it.
    func checkDeadAir() {
        dispatchPrecondition(condition: .onQueue(.main))
        // The destructive confirmation freezes the watch, as it does
        // presence: neither ask over it nor pull the question out from under it.
        guard case .recording(
            let id, let title, let startedAt, let systemAudio, let endDetected
        ) = state, discardConfirmToken == nil else { return }
        let quiet = deadAir.quietSeconds
        switch MeetingDeadAirWatch.action(
            prompting: silencePrompt, endDetected: endDetected,
            eligible: watchScope == .unknown && MeetingPolicy.shared.endBehavior != .never,
            quietSeconds: quiet, threshold: deadAirPromptSeconds
        ) {
        case .ask:
            silencePrompt = true
            state = .recording(
                id: id, title: title, startedAt: startedAt,
                systemAudio: systemAudio, endDetected: true)
            veloraLog("Velora: meeting \(id) silent on both tracks for \(Int(quiet)) s — asking whether to finish")
        case .withdraw:
            silencePrompt = false
            guard endDetected else { return }
            state = .recording(
                id: id, title: title, startedAt: startedAt,
                systemAudio: systemAudio, endDetected: false)
            veloraLog("Velora: meeting \(id) silence question withdrawn")
        case .none:
            break
        }
    }

    /// Commits completed live rolling passages into durable meeting segments,
    /// indexing per-speaker chunks in chronological order so `MeetingProcessor`
    /// can proceed directly to notes generation.
    static func commitPromotedPassages(
        _ passages: [MeetingLivePassage],
        meetingID: String,
        in store: MeetingStore
    ) {
        var chunkBySpeaker: [MeetingSpeaker: Int] = [:]
        for passage in passages.sorted(by: { ($0.startMs, $0.key) < ($1.startMs, $1.key) }) {
            let speaker: MeetingSpeaker = passage.speaker == "me" ? .me : .them
            let idx = chunkBySpeaker[speaker, default: 0]
            chunkBySpeaker[speaker] = idx + 1
            store.appendSegment(MeetingSegment(
                meetingID: meetingID,
                speaker: speaker,
                chunkIndex: idx,
                startMs: passage.startMs,
                endMs: passage.endMs,
                text: passage.text))
        }
    }

    func confirmMeetingEnded() {
        guard case .recording(_, _, _, _, true) = state else { return }
        cancelEndCountdown()
        // The user affirmed the detected end in the HUD: a user stop, and
        // like every user stop it does not wait for any hold.
        stopRecording(reason: .user)
    }

    func keepMeetingRecording() {
        guard case .recording(
            let id, let title, let startedAt, let systemAudio, true
        ) = state else { return }
        cancelEndCountdown()
        if silencePrompt {
            // Asks again only after another full quiet period.
            silencePrompt = false
            deadAir.restart()
        }
        state = .recording(
            id: id, title: title, startedAt: startedAt,
            systemAudio: systemAudio, endDetected: false)
        veloraLog("Velora: meeting end suggestion dismissed — keeping recording")
    }

    /// Arms end-of-meeting watching for a capture that just started. The
    /// scope binds the watch to this call's transport and decides the absence
    /// streak; manual recordings can never latch mic evidence.
    private func armEndWatch(
        channel: MeetingChannel, callConfirmed: Bool, micBacked: Bool
    ) {
        watchScope = .forChannel(channel)
        recordingMicEvidence = micBacked && watchScope != .unknown
        // Held end confirmation (V-24): at least the default 3 consecutive
        // absent polls, keeping longer streaks for browser/manual scopes.
        endWatch = MeetingEndWatch(
            holdThreshold: max(
                MeetingEndWatch.defaultHoldThreshold, watchScope.endThreshold),
            confirmed: callConfirmed,
            boundCallID: watchScope.callKey)
        detector.setEndWatch(true)
    }

    /// The bound call dropped but a different identified call is live:
    /// rebind scope + watch to it and cancel the hold (V-24), instead of
    /// ending a meeting that merely moved calls.
    private func rebindWatch(to presence: MeetingPresence) {
        _ = endWatch.observe(presence: .differentCall(
            callID: MeetingWatchScope.callKey(for: presence)))
        rebindScope(to: presence)
    }

    private func rebindScope(to presence: MeetingPresence) {
        watchScope = .forChannel(presence.channel)
        recordingMicEvidence = presence.micBacked && watchScope != .unknown
        veloraLog(
            "Velora: meeting call switched to \(presence.source) — "
            + "end hold cancelled, watch rebound")
    }

    /// Disarms watching and withdraws any open destructive confirmation.
    private func settleEndWatch() {
        cancelEndCountdown()
        detector.setEndWatch(false)
        endWatch = MeetingEndWatch()
        recordingMicEvidence = false
        watchScope = .unknown
        if let token = discardConfirmToken {
            discardConfirmToken = nil
            VisibleAlert.dismiss(token)
        }
    }

    private func consentAlert(title: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = Self.consentDescription
        alert.addButton(withTitle: "Start Meeting Notes")
        alert.addButton(withTitle: "Not Now")
        return alert
    }

    private func beginCapture(
        title: String, source: String?, calendarID: String?,
        channel: MeetingChannel,
        callConfirmed: Bool = false, micBacked: Bool = false,
        foregroundAlreadyOwned: Bool = false
    ) {
        let mayStart = state == .idle
            || (foregroundAlreadyOwned && state == .preparing(title: "Checking call…"))
        guard !terminating, mayStart else { return }
        guard foregroundAlreadyOwned || !foregroundBusy() else {
            showError("Finish the current dictation or file transcription first")
            return
        }
        let id = UUID().uuidString
        pendingMetadata = (source, calendarID)
        pendingMeetingID = id
        let placeholderStart = Date()
        store.insertRecording(MeetingRecord(
            id: id, title: title,
            startedAt: placeholderStart, endedAt: placeholderStart,
            sourceApp: source, calendarEventID: calendarID,
            status: .recording,
            micPath: "\(id)/me.caf",
            systemPath: MeetingSystemAudioPolicy.relativePath(meetingID: id)))
        state = .preparing(title: title)
        capture.start(
            meetingID: id, title: title, livePreview: livePreview.enabled
        ) { [weak self] result in
            guard let self else { return }
            guard !self.terminating else {
                if self.capture.isCapturing {
                    self.capture.stop(cancelled: true) { [weak self] _ in
                        guard let self else { return }
                        Self.deleteAbandoned(meetingID: id, in: self.store)
                    }
                } else {
                    Self.deleteAbandoned(meetingID: id, in: self.store)
                }
                self.pendingMetadata = nil
                self.pendingMeetingID = nil
                self.state = .idle
                return
            }
            switch result {
            case .failure(let error):
                veloraLog("Velora: meeting \(id) capture failed to start: \(error.localizedDescription)")
                self.pendingMetadata = nil
                self.pendingMeetingID = nil
                Self.deleteAbandoned(meetingID: id, in: self.store)
                self.state = .idle
                self.sounds.play(.error)
                self.showError(error.localizedDescription)
            case .success(let start):
                let recording = MeetingRecord(
                    id: id, title: title,
                    startedAt: start.startedAt, endedAt: start.startedAt,
                    sourceApp: source, calendarEventID: calendarID,
                    status: .recording,
                    micPath: start.micRelativePath,
                    systemPath: start.systemRelativePath)
                self.store.insertRecording(recording)
                self.livePreview.begin(meetingID: id)
                self.state = .recording(
                    id: id, title: title,
                    startedAt: start.startedAt, systemAudio: start.systemAudio,
                    endDetected: false)
                self.armEndWatch(
                    channel: channel, callConfirmed: callConfirmed, micBacked: micBacked)
                self.startDeadAirWatch()
                if let cue = Self.startSound(for: start) {
                    self.sounds.play(cue)
                }
                veloraLog(
                    "Velora: meeting \(id) recording started "
                    + "(computer audio: \(start.systemAudio ? "yes" : "no"), "
                    + "microphone silent: \(start.microphoneSilent ? "yes" : "no"))")
                if let warning = start.warning {
                    veloraLog("Velora: meeting capture degraded: \(warning)")
                }
                if start.microphoneSilent {
                    self.microphoneSilenceDidChange(.neverHeard)
                }
            }
        }
    }

    /// A degraded start (no computer audio, a silent microphone) skips the
    /// start sound, which would tell the user all is well.
    static func startSound(for start: MeetingCaptureStart) -> SoundPlayer.Cue? {
        guard start.warning == nil, !start.microphoneSilent else { return nil }
        return .start
    }

    /// The error on a capture Velora abandoned but SQLite wouldn't delete.
    private static let undeletedMessage =
        "Velora stopped this recording but couldn't delete it. Choose Delete to remove it."

    // Test seam: internal so Selftest can reach it.
    /// Deletes a capture Velora abandoned (Discard, a failed start, quitting).
    /// When SQLite refuses, the row is marked failed instead, so the pane
    /// offers Delete rather than listing a recording nothing runs, and a
    /// relaunch doesn't recover it as a meeting. The audio goes either way:
    /// an abandoned capture's audio is never wanted, and a failed row that
    /// kept it would offer Retry.
    static func deleteAbandoned(
        meetingID: String, in store: MeetingStore,
        log: (String) -> Void = veloraLog
    ) {
        guard !store.delete(meetingID: meetingID) else {
            return
        }

        if !store.removeAudioDirectory(meetingID: meetingID) {
            log("Velora: abandoned meeting \(meetingID) audio could not be removed")
        }

        // Neither write landed: the row stays a recording (with its audio
        // gone, the next launch's recovery drops it) and nothing changed to
        // announce, so the log is the only trail.
        guard store.markFailed(meetingID: meetingID, error: undeletedMessage) else {
            log("Velora: abandoned meeting \(meetingID) could not be deleted or marked failed")
            return
        }
        NotificationCenter.default.post(name: .veloraMeetingsChanged, object: nil)
    }

    private func discardActiveCapture() {
        guard case .recording(let id, let title, _, _, _) = state else { return }
        capture.noteEndReason(.user)
        settleEndWatch()
        discardingMeetingID = id
        state = .preparing(title: "Discarding \(title)…")
        sounds.play(.stop)
        capture.stop(cancelled: false) { [weak self] _ in
            guard let self else { return }
            self.livePreview.stopAndDrain { [weak self] in
                guard let self else { return }
                Self.deleteAbandoned(meetingID: id, in: self.store)
                self.pendingMeetingID = nil
                self.pendingMetadata = nil
                self.discardingMeetingID = nil
                self.onRecordingEnded?(.discarded)
                self.state = .idle
                let callbacks = self.finishCallbacks
                self.finishCallbacks.removeAll()
                callbacks.forEach { $0() }
            }
        }
    }

    /// Watchdog status surfacing (V-23): a reconnect flips the recording
    /// back to "Mic + Mac audio"; loss is logged here and also arrives via
    /// `systemAudioDidFail`, which owns the state flip and error sound.
    private func systemAudioStatusDidChange(_ status: SystemAudioWatchdog.State) {
        switch status {
        case .restarting(let attempt):
            veloraLog("Velora: computer audio reconnecting (attempt \(attempt))")
        case .reconnected(let attemptsUsed):
            veloraLog(
                "Velora: computer audio reconnected after "
                + "\(attemptsUsed) attempt(s)")
            guard case .recording(
                let id, let title, let startedAt, false, let endDetected
            ) = state else { return }
            state = .recording(
                id: id, title: title, startedAt: startedAt,
                systemAudio: true, endDetected: endDetected)
        case .lost:
            veloraLog("Velora: computer audio lost — continuing mic only")
        case .healthy:
            break
        }
    }

    private func systemAudioDidFail(_ message: String) {
        guard case .recording(
            let id, let title, let startedAt, true, let endDetected
        ) = state else { return }
        state = .recording(
            id: id, title: title, startedAt: startedAt,
            systemAudio: false, endDetected: endDetected)
        sounds.play(.error)
        veloraLog("Velora: meeting computer audio stopped: \(message)")
    }

    /// Applies `MeetingSilenceAlert`. The capture watch reports again at
    /// 30 s even when startup already flagged the mic; the policy absorbs it.
    private func microphoneSilenceDidChange(_ change: MeetingMicrophoneSilence) {
        guard state.isRecording else { return }
        switch silenceAlert.update(change) {
        case .alert:
            microphoneSilent = true
            sounds.play(.error)
            onMicrophoneSilence?(true)
        case .mark:
            microphoneSilent = true
        case .clear:
            microphoneSilent = false
            onMicrophoneSilence?(false)
        case .none:
            break
        }
    }

    private func microphoneDidFail(_ message: String) {
        guard state.isRecording else { return }
        // A meeting without a reliable local track should not keep appearing
        // healthy. Stop immediately, retain whatever was captured, and tell
        // the user exactly what happened.
        stopRecording(reason: .error)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Microphone recording stopped"
        alert.informativeText = "Velora stopped the meeting because it could no longer write microphone audio (\(message)). Audio captured before the failure will still be saved and processed."
        alert.addButton(withTitle: "OK")
        VisibleAlert.present(alert) { _ in }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Meeting capture unavailable"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        VisibleAlert.present(alert) { _ in }
    }

}

/// How one recording surfaces a silent microphone. A mic that never
/// delivered sound is the wrong device or a closed lid: that raises the
/// alarm, once per meeting. Zeros after real sound (a hardware mute, a
/// Bluetooth route change) only mark the row, and recovery makes no sound.
///
///     .neverHeard ─► .alert  (first time only, else .mark)
///     .afterSound ─► .mark
///     .sound      ─► .clear  (when marked)
struct MeetingSilenceAlert {
    enum Action: Equatable {
        /// Error sound, HUD notice, and the row's silent mark.
        case alert
        /// The row's silent mark only.
        case mark
        /// Clear the mark, quietly.
        case clear
        case none
    }

    private var silent = false
    private var alerted = false

    mutating func update(_ change: MeetingMicrophoneSilence) -> Action {
        if change == .sound {
            guard silent else { return .none }
            silent = false
            return .clear
        }
        guard !silent else { return .none }
        silent = true
        guard change == .neverHeard, !alerted else { return .mark }
        alerted = true
        return .alert
    }
}

/// How long both tracks of a recording have been quiet. Capture queues
/// report peaks; the main queue reads the result.
///
///     peak ≥ quietPeak (either track) ─► quiet clock restarts
///     quietSeconds ≥ prompt threshold ─► the coordinator asks (no countdown)
final class MeetingDeadAirWatch {
    /// Peaks below this (about −34 dBFS) hold no nearby speech: room tone
    /// and fans stay under it, while talking or typing at the Mac and a
    /// call's remote voices cross it.
    static let quietPeak: Float = 0.02
    static let defaultSilenceSeconds: TimeInterval = 300

    private let lock = NSLock()
    private let now: () -> TimeInterval
    private var lastSoundAt: TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
        lastSoundAt = now()
    }

    /// Any thread. A quiet buffer costs one comparison.
    func observe(peak: Float?) {
        guard let peak, peak >= Self.quietPeak else { return }
        let time = now()
        lock.lock(); lastSoundAt = time; lock.unlock()
    }

    func restart() {
        let time = now()
        lock.lock(); lastSoundAt = time; lock.unlock()
    }

    var quietSeconds: TimeInterval {
        let time = now()
        lock.lock(); defer { lock.unlock() }
        return max(0, time - lastSoundAt)
    }

    enum Action: Equatable { case ask, withdraw, none }

    /// The silence question's whole policy. `eligible`: a manual recording
    /// (no call bound to the watch) whose end prompts are allowed.
    /// It asks once quiet reaches `threshold`, never over another end
    /// question, and withdraws when sound returns, a call binds the watch,
    /// or something else already cleared the question.
    static func action(
        prompting: Bool, endDetected: Bool, eligible: Bool,
        quietSeconds: TimeInterval, threshold: TimeInterval
    ) -> Action {
        if prompting {
            return !endDetected || !eligible || quietSeconds < threshold ? .withdraw : .none
        }
        return eligible && !endDetected && quietSeconds >= threshold ? .ask : .none
    }
}
