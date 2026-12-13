import CoreAudio
import Foundation

/// What one dictation does to whatever else is playing.
enum PlaybackDecision: String, Equatable {
    /// Leave other audio alone.
    case none
    /// Low-pass filter background audio so beat and bass stay warm under your voice.
    case muffle
    /// Duck the output volume, and put it back afterwards.
    case lower
    /// Mute the output device, and unmute it afterwards.
    case mute
    /// Pause one unambiguous dedicated player, and resume it afterwards.
    case pause
}

/// A decision and the reason for it. The reason is logged once per take, so a
/// take that fell back to Lower when the user expected Muffle (or skipped when
/// nothing was playing) can be explained from velora-app.log instead of guessed at.
struct PlaybackPlan: Equatable {
    let decision: PlaybackDecision
    let reason: String
    /// When true, wait until microphone capture has opened and settled the
    /// audio route before applying the lever. Used for shared Bluetooth
    /// headsets (AirPods) so ducking applies to HFP after the A2DP → HFP
    /// profile switch instead of ducking A2DP and getting overwritten by HFP.
    var deferUntilCaptureStarts: Bool = false

    static func none(_ reason: String) -> PlaybackPlan {
        PlaybackPlan(decision: .none, reason: reason)
    }
}

/// The table that decides between muffling, lowering, muting, pausing, and doing nothing.
///
/// Three rules are load-bearing and come from real macOS audio constraints:
///
/// - **Never pause or muffle when a Bluetooth headset is also the microphone.**
///   Opening a Bluetooth headset's microphone moves it onto its low-bandwidth
///   two-way HFP route; pausing kills the podcast, and opening an aggregate
///   process tap on HFP causes audio dropouts. Lowering the volume (or muting
///   if requested) leaves the route intact.
/// - **Never run two playback levers on the same take.** Every lever owns its
///   own restore, so acquiring a new lever releases any opposing one first.
/// - **Never blind-toggle browsers or ambiguous players when pausing.** Pause
///   requires one unambiguous dedicated player (Music or Spotify) and a complete
///   Core Audio snapshot. Muffle works with any app without ever pausing it.
enum PlaybackPolicy {
    /// A mode that wants its own say. `keepPlaying` outranks everything; other
    /// overrides still respect mute/silence, empty playback, and the shared-headset rule.
    enum Override: String, Equatable, CaseIterable {
        case keepPlaying
        case muffle
        case lower
        case mute
        case pause

        var behavior: SoundWhileRecording {
            switch self {
            case .keepPlaying: return .keepPlaying
            case .muffle: return .muffle
            case .lower: return .lower
            case .mute: return .mute
            case .pause: return .pause
            }
        }
    }

    struct Evidence: Equatable {
        var override: Override? = nil
        var soundWhileRecording: SoundWhileRecording = .muffle
        var supportsMuffle: Bool = SoundWhileRecording.supportsMuffle
        var outputMuted = false
        /// Master volume 0...1, or nil when the output has no settable volume.
        var outputVolume: Float? = 1
        /// The microphone dictation will open is the default output device.
        var micIsOutputDevice = false
        /// The microphone and the output are both Bluetooth, even when they are
        /// not the same device object (one headset can appear as two).
        var micAndOutputBothBluetooth = false
        /// Dedicated players (Music/Spotify) actively producing audio.
        var dedicatedPlayerCount = 0
        /// Processes producing audio that are not dedicated players: browsers,
        /// videos, games, call clients, CLI players, anything else.
        var otherAudioCount = 0
        /// Every non-dedicated producer is a browser.
        var onlyBrowserAudio = false
        /// False when Core Audio could not be read; a pause is never requested
        /// on an incomplete picture.
        var snapshotComplete = true

        var hasAnyOtherAudio: Bool {
            dedicatedPlayerCount > 0 || otherAudioCount > 0
        }
    }

    static func decide(_ evidence: Evidence) -> PlaybackPlan {
        let wanted = evidence.override?.behavior ?? evidence.soundWhileRecording

        // 1. Keep Playing always wins, regardless of hardware.
        if wanted == .keepPlaying {
            let reason = evidence.override != nil
                ? "the mode keeps other audio playing"
                : "sound while recording is set to Keep Playing"
            return .none(reason)
        }

        // 2. Nothing to do when the output makes no sound.
        if evidence.outputMuted {
            return .none("the output is muted")
        }
        if let volume = evidence.outputVolume, volume <= 0 {
            return .none("the output volume is zero")
        }

        // 3. Nothing else is producing audio — avoid creating a tap or lowering volume.
        if evidence.snapshotComplete && !evidence.hasAnyOtherAudio {
            return .none("nothing else is playing")
        }

        // 4. Shared headset / same mic+output device: never pause or muffle,
        //    and wait until the Bluetooth mic has settled into HFP before
        //    lowering/muting so the A2DP → HFP switch does not override it.
        if evidence.micIsOutputDevice || evidence.micAndOutputBothBluetooth {
            if wanted == .mute {
                return PlaybackPlan(
                    decision: .mute,
                    reason: "muting shared playback device while recording",
                    deferUntilCaptureStarts: true)
            }
            return lowerPlan(
                evidence,
                "the dictation microphone is the playback device",
                deferUntilCaptureStarts: true)
        }

        // 5. Apply the requested behavior.
        switch wanted {
        case .muffle:
            if evidence.supportsMuffle {
                return PlaybackPlan(decision: .muffle, reason: "muffling background audio")
            }
            return lowerPlan(evidence, "muffle requires macOS 14.2 or later; lowering instead")
        case .lower:
            return lowerPlan(evidence, "lowering background audio volume")
        case .mute:
            return PlaybackPlan(decision: .mute, reason: "muting background audio")
        case .pause:
            return pausePlan(evidence, "pausing dedicated player")
        case .keepPlaying:
            return .none("sound while recording is set to Keep Playing")
        }
    }

    /// Lowering needs a device that will accept it; without one the honest
    /// answer is to do nothing rather than fall back to a pause.
    private static func lowerPlan(
        _ evidence: Evidence, _ reason: String, deferUntilCaptureStarts: Bool = false
    ) -> PlaybackPlan {
        guard evidence.outputVolume != nil else {
            return .none("\(reason), but the output has no settable volume")
        }
        return PlaybackPlan(
            decision: .lower, reason: reason,
            deferUntilCaptureStarts: deferUntilCaptureStarts)
    }

    private static func pausePlan(_ evidence: Evidence, _ reason: String) -> PlaybackPlan {
        guard evidence.snapshotComplete else {
            return .none("\(reason), but the audio state could not be read")
        }
        guard evidence.dedicatedPlayerCount == 1, evidence.otherAudioCount == 0 else {
            return .none("\(reason), but no single dedicated player is playing")
        }
        return PlaybackPlan(decision: .pause, reason: reason)
    }
}

/// Whether applying one lever must first release another.
enum PlaybackLevers {
    /// The lever to release before acquiring `wanted`, or nil when nothing is
    /// held, nothing is wanted, or the same lever stays.
    static func releaseBefore(
        _ wanted: PlaybackDecision, active: PlaybackDecision
    ) -> PlaybackDecision? {
        guard wanted != .none, active != .none, wanted != active else { return nil }
        return active
    }
}

/// Reads the outside world for `PlaybackPolicy`. The only part of this file
/// that talks to Core Audio, so the table above stays pure and testable.
enum PlaybackProbe {
    static func evidence(
        micUID: String?,
        override: PlaybackPolicy.Override? = nil,
        soundWhileRecording: SoundWhileRecording,
        supportsMuffle: Bool = SoundWhileRecording.supportsMuffle,
        volume: OutputVolumeControlling = SystemOutputVolume(),
        snapshot: MediaPlaybackCoordinator.Snapshot = MediaPlaybackSystem.snapshot(),
        inputDevices: [AudioInputDevices.Device] = AudioInputDevices.current(),
        transport: (AudioDeviceID) -> UInt32 = AudioInputDevices.transport
    ) -> PlaybackPolicy.Evidence {
        let outputID = volume.defaultDevice()
        let micDevice = micUID.flatMap { uid in
            inputDevices.first(where: { $0.uid == uid })
        }
        let outputTransport = outputID.map { transport($0) }
        let micIsOutput = micDevice.map { device in
            outputID.map { $0 == device.id } ?? false
        } ?? false
        let bothBluetooth = (outputTransport.map { AudioTransport.isBluetooth($0) } ?? false)
            && (micDevice?.isBluetooth ?? false)

        let dedicated = snapshot.playing.count
        let others = snapshot.allPlaying.subtracting(snapshot.playing).count
        let onlyBrowsers = !snapshot.allPlaying.isEmpty
            && snapshot.allPlaying.subtracting(snapshot.playing).allSatisfy { process in
                snapshot.bundleIDs[process].map(MediaPlaybackSystem.isBrowserPlaybackCandidate) == true
            }

        return PlaybackPolicy.Evidence(
            override: override,
            soundWhileRecording: soundWhileRecording,
            supportsMuffle: supportsMuffle,
            outputMuted: outputID.flatMap { volume.isMuted(device: $0) } ?? false,
            outputVolume: outputID.flatMap { volume.readVolume(device: $0) },
            micIsOutputDevice: micIsOutput,
            micAndOutputBothBluetooth: bothBluetooth,
            dedicatedPlayerCount: dedicated,
            otherAudioCount: others,
            onlyBrowserAudio: others > 0 ? onlyBrowsers : false,
            snapshotComplete: snapshot.isComplete)
    }
}

/// Applies at most one playback decision per take, and undoes exactly what it
/// applied. Calls belong to the main queue.
final class DictationPlayback {
    private let media: MediaPlaybackCoordinator
    private let ducking: OutputDuckingController
    private let muffle: AudioMuffleControlling
    private var takeGeneration: UInt64 = 0
    private var pendingDeferredPlan: PlaybackPlan?
    private(set) var applied: PlaybackDecision = .none
    private(set) var lastPlan: PlaybackPlan?

    init(
        media: MediaPlaybackCoordinator,
        ducking: OutputDuckingController,
        muffle: AudioMuffleControlling = AudioMuffleFactory.makeDefault()
    ) {
        self.media = media
        self.ducking = ducking
        self.muffle = muffle
    }

    func apply(_ plan: PlaybackPlan) {
        takeGeneration &+= 1
        pendingDeferredPlan = nil
        lastPlan = plan
        if let release = PlaybackLevers.releaseBefore(plan.decision, active: applied) {
            releaseLever(release)
        }
        if plan.deferUntilCaptureStarts, plan.decision != .none {
            pendingDeferredPlan = plan
            veloraLog("Velora: playback \(plan.decision.rawValue) (deferred until mic settles) — \(plan.reason)")
            return
        }
        engage(plan, generation: takeGeneration)
    }

    /// Engages a deferred playback plan once microphone capture is live and the
    /// Bluetooth headset route has settled into HFP.
    func applyDeferredAfterCaptureStart() {
        guard let plan = pendingDeferredPlan else { return }
        pendingDeferredPlan = nil
        engage(plan, generation: takeGeneration)
    }

    private func engage(_ plan: PlaybackPlan, generation activeGeneration: UInt64) {
        switch plan.decision {
        case .none:
            break
        case .muffle:
            let started = muffle.startMuffling { [weak self] in
                self?.handleMuffleFallback(for: activeGeneration)
            }
            if started {
                applied = .muffle
            } else {
                // Synchronous start failure (e.g. macOS < 14.2): fall back to Lower.
                ducking.duckForDictation()
                applied = ducking.isDucked ? .lower : .none
            }
        case .lower:
            ducking.duckForDictation()
            applied = ducking.isDucked ? .lower : .none
        case .mute:
            ducking.muteForDictation()
            if ducking.isMutedByDictation {
                applied = .mute
            } else {
                // Device lacks a settable mute control; fall back to lowering volume.
                ducking.duckForDictation()
                applied = ducking.isDucked ? .lower : .none
            }
        case .pause:
            media.pauseForDictation()
            applied = .pause
        }
        veloraLog("Velora: playback \(plan.decision.rawValue) — \(plan.reason)")
    }

    /// Normal end of a take. Invalidates any in-flight muffle fallback and
    /// restores whichever lever was active.
    func restore() {
        takeGeneration &+= 1
        pendingDeferredPlan = nil
        muffle.stopMuffling()
        media.restoreAfterDictation()
        ducking.restoreAfterDictation()
        applied = .none
    }

    /// Action Mode is about to change playback deliberately — release immediately.
    func restoreBeforeAction() {
        takeGeneration &+= 1
        pendingDeferredPlan = nil
        muffle.stopImmediatelyForTermination()
        media.restoreBeforeAction()
        ducking.restoreAfterDictation()
        applied = .none
    }

    func restoreForTermination() {
        takeGeneration &+= 1
        pendingDeferredPlan = nil
        muffle.stopImmediatelyForTermination()
        media.restoreImmediatelyForTermination()
        ducking.restoreImmediatelyForTermination()
        applied = .none
    }

    private func handleMuffleFallback(for generation: UInt64) {
        // Ignore stale async callbacks arriving after the take ended or a new take began.
        guard generation == takeGeneration, applied == .muffle else { return }
        ducking.duckForDictation()
        applied = ducking.isDucked ? .lower : .none
        veloraLog("Velora: playback switched from muffle to \(applied.rawValue)")
    }

    private func releaseLever(_ lever: PlaybackDecision) {
        switch lever {
        case .muffle: muffle.stopImmediatelyForTermination()
        case .pause: media.restoreAfterDictation()
        case .lower, .mute: ducking.restoreAfterDictation()
        case .none: break
        }
        applied = .none
    }
}
