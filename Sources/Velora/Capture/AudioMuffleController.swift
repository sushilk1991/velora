import AppKit
import CoreAudio
import Foundation

extension Notification.Name {
    /// Posted on the main queue when Muffle detects that macOS System Audio
    /// Recording permission is missing or restored. `userInfo["needsPermission"]`
    /// carries a `Bool`.
    static let veloraMufflePermissionStateChanged = Notification.Name(
        "VeloraMufflePermissionStateChanged")
}

/// Narrow seam around real-time system-audio muffling so `DictationPlayback`
/// and selftests can verify fallback and cancellation without touching Core Audio.
protocol AudioMuffleControlling: AnyObject {
    /// Engages muffling for the active dictation take. Returns `false` if
    /// muffling cannot start at all; otherwise invokes `onFallback` on the main
    /// queue if permission is denied or the audio pipeline fails mid-take.
    func startMuffling(onFallback: @escaping () -> Void) -> Bool
    /// Smoothly fades background audio back to normal clarity and releases the tap.
    func stopMuffling()
    /// Immediately tears down the tap without waiting for fade-out (app quit / Action Mode).
    func stopImmediatelyForTermination()
}

/// Real-time 4th-order Linkwitz-Riley low-pass filter (two cascaded 2nd-order
/// Butterworth stages at 24 dB/oct) with smooth wet/dry crossfade.
///
/// Keeps kick and bass fundamentals warm beneath your voice while tucking
/// vocals, cymbals, and speech-band mids far out of the way. Uses `Double`
/// coefficients and Direct Form II Transposed state so low cutoffs remain
/// numerically clean up to 192 kHz.
///
/// The transition sweeps the cutoff down from near-transparent (18 kHz) on a
/// log scale instead of crossfading dry against filtered audio: a crossfade
/// sums two signals with different phase and sounds like a swoosh or flutter.
/// A short output fade-in masks the instant the tap takes over playback.
struct MuffleLowPassFilter {
    static let defaultCutoffHz: Double = 350.0
    static let defaultMuffleGain: Double = 0.50
    static let openCutoffHz: Double = 18_000.0
    static let attackSeconds: Double = 0.30
    static let releaseSeconds: Double = 0.40
    static let fadeInSeconds: Double = 0.04
    /// Coefficients are recomputed this often during a sweep, not every sample.
    private static let coefficientInterval = 16

    private struct Biquad {
        var b0: Double = 1
        var b1: Double = 0
        var b2: Double = 0
        var a1: Double = 0
        var a2: Double = 0
        var z1: Double = 0
        var z2: Double = 0

        mutating func configureLowPass(cutoffHz: Double, sampleRate: Double) {
            let safeRate = max(8_000.0, sampleRate)
            let clampedCutoff = min(max(40.0, cutoffHz), safeRate * 0.45)
            // Butterworth Q = 1 / sqrt(2); cascading two gives Linkwitz-Riley 4th-order
            // (24 dB/oct slope, -6 dB at cutoff, zero resonant peak).
            let q = 0.7071067811865476
            let omega = 2.0 * Double.pi * clampedCutoff / safeRate
            let cosW = cos(omega)
            let sinW = sin(omega)
            let alpha = sinW / (2.0 * q)
            let a0 = 1.0 + alpha
            b0 = ((1.0 - cosW) * 0.5) / a0
            b1 = (1.0 - cosW) / a0
            b2 = ((1.0 - cosW) * 0.5) / a0
            a1 = (-2.0 * cosW) / a0
            a2 = (1.0 - alpha) / a0
        }

        mutating func reset() {
            z1 = 0
            z2 = 0
        }

        @inline(__always)
        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    private(set) var sampleRate: Double
    let cutoffHz: Double
    let muffleGain: Double

    /// Linear progress `0...1` along the wet/dry envelope (`0` = dry, `1` = fully muffled).
    private(set) var mixProgress: Double = 0
    private(set) var targetMix: Double = 0

    private var leftStage1 = Biquad()
    private var leftStage2 = Biquad()
    private var rightStage1 = Biquad()
    private var rightStage2 = Biquad()
    private var attackStep: Double = 0
    private var releaseStep: Double = 0
    private var fadeInStep: Double = 1
    private var fadeInProgress: Double = 1
    private var appliedProgress: Double = -1
    private var samplesUntilUpdate = 0
    private var cachedMix: Double = .nan
    private var cachedFade: Double = .nan
    private var cachedLevel: Double = 0

    init(
        sampleRate: Double = 48_000,
        cutoffHz: Double = defaultCutoffHz,
        muffleGain: Double = defaultMuffleGain
    ) {
        self.sampleRate = max(8_000, sampleRate)
        self.cutoffHz = cutoffHz
        self.muffleGain = muffleGain
        reconfigure(sampleRate: self.sampleRate)
    }

    mutating func reconfigure(sampleRate: Double) {
        self.sampleRate = max(8_000, sampleRate)
        attackStep = 1.0 / max(1.0, self.sampleRate * Self.attackSeconds)
        releaseStep = 1.0 / max(1.0, self.sampleRate * Self.releaseSeconds)
        fadeInStep = 1.0 / max(1.0, self.sampleRate * Self.fadeInSeconds)
        appliedProgress = -1
        applyCoefficients()
    }

    mutating func reset(mix: Double = 0, target: Double = 0, fadeIn: Bool = false) {
        leftStage1.reset()
        leftStage2.reset()
        rightStage1.reset()
        rightStage2.reset()
        mixProgress = max(0, min(1, mix))
        targetMix = max(0, min(1, target))
        fadeInProgress = fadeIn ? 0 : 1
        appliedProgress = -1
        applyCoefficients()
    }

    /// Fades the output in from silence, for the moment the tap takes over.
    mutating func startFadeIn() {
        fadeInProgress = 0
    }

    var outputGain: Double { 0.5 - 0.5 * cos(fadeInProgress * Double.pi) }

    @inline(__always)
    private static func shaped(_ progress: Double) -> Double {
        // Quarter-sine ease-out: begins rolling off immediately from sample 0
        // without a flat full-volume plateau (important on high-latency
        // Bluetooth outputs like AirPods), eases softly into and out of full
        // muffle, and is continuous if direction reverses mid-sweep.
        let clamped = max(0, min(1, progress))
        return sin(clamped * Double.pi * 0.5)
    }

    /// Cutoff for the current envelope position, swept on a log scale.
    private var currentCutoffHz: Double {
        let open = min(Self.openCutoffHz, sampleRate * 0.45)
        let closed = min(cutoffHz, open)
        let shapedProgress = Self.shaped(mixProgress)
        return exp(log(open) + (log(closed) - log(open)) * shapedProgress)
    }

    private mutating func applyCoefficients() {
        guard appliedProgress != mixProgress else { return }
        appliedProgress = mixProgress
        let cutoff = currentCutoffHz
        leftStage1.configureLowPass(cutoffHz: cutoff, sampleRate: sampleRate)
        leftStage2.configureLowPass(cutoffHz: cutoff, sampleRate: sampleRate)
        rightStage1.configureLowPass(cutoffHz: cutoff, sampleRate: sampleRate)
        rightStage2.configureLowPass(cutoffHz: cutoff, sampleRate: sampleRate)
    }

    mutating func setTargetMix(_ target: Double) {
        targetMix = max(0, min(1, target))
    }

    var isFullyDry: Bool {
        targetMix <= 0 && mixProgress <= 0
    }

    /// Processes one stereo frame and returns the clamped output pair.
    @inline(__always)
    mutating func processStereo(left: Float, right: Float) -> (Float, Float) {
        let inL = left.isFinite ? Double(left) : 0
        let inR = right.isFinite ? Double(right) : 0

        if mixProgress < targetMix {
            mixProgress = min(targetMix, mixProgress + attackStep)
        } else if mixProgress > targetMix {
            mixProgress = max(targetMix, mixProgress - releaseStep)
        }
        if fadeInProgress < 1 {
            fadeInProgress = min(1, fadeInProgress + fadeInStep)
        }
        samplesUntilUpdate -= 1
        if samplesUntilUpdate <= 0 {
            samplesUntilUpdate = Self.coefficientInterval
            applyCoefficients()
        }

        // Level follows the same curve as the cutoff, so the music dims as it
        // darkens, with no step at either end. It depends only on mixProgress,
        // fadeInProgress and the immutable muffleGain, so it is recomputed only
        // when one of the two progress values moves (skips per-frame sin and cos
        // in steady state). Add any new input to this key. NaN keys force the
        // first frame to compute.
        if mixProgress != cachedMix || fadeInProgress != cachedFade {
            cachedLevel = (1.0 - Self.shaped(mixProgress) * (1.0 - muffleGain)) * outputGain
            cachedMix = mixProgress
            cachedFade = fadeInProgress
        }
        let outL = leftStage2.process(leftStage1.process(inL)) * cachedLevel
        let outR = rightStage2.process(rightStage1.process(inR)) * cachedLevel
        return (Self.clampSample(outL), Self.clampSample(outR))
    }

    /// Processes one Core Audio callback's tap input buffers into the hardware
    /// output buffers without allocating on the realtime thread.
    ///
    /// Returns the peak absolute input sample observed in this block so the
    /// controller can distinguish real system audio from TCC-denied digital zero.
    @discardableResult
    mutating func processBuffers(
        inputList: UnsafePointer<AudioBufferList>,
        inputBufferOffset: Int,
        inputBufferCount: Int,
        outputList: UnsafeMutablePointer<AudioBufferList>,
        writeSilence: Bool
    ) -> Float {
        let inBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputList))
        let outBuffers = UnsafeMutableAudioBufferListPointer(outputList)

        guard inputBufferCount > 0,
              inputBufferOffset >= 0,
              inputBufferOffset + inputBufferCount <= inBuffers.count,
              !outBuffers.isEmpty
        else {
            Self.zeroOutput(outBuffers)
            return 0
        }

        // Inspect peak input level and decode stereo samples from either
        // interleaved (1 buffer, 2 ch) or non-interleaved (2 buffers, 1 ch each)
        // Float32 tap layouts.
        let inFirst = inBuffers[inputBufferOffset]
        let inInterleaved = inputBufferCount == 1
        let inChannels = max(1, Int(inFirst.mNumberChannels))
        let inFrameCount: Int
        if inInterleaved {
            inFrameCount = Int(inFirst.mDataByteSize) / (MemoryLayout<Float>.size * inChannels)
        } else {
            inFrameCount = Int(inFirst.mDataByteSize) / MemoryLayout<Float>.size
        }

        guard inFrameCount > 0, let inPtr0 = inFirst.mData?.assumingMemoryBound(to: Float.self)
        else {
            Self.zeroOutput(outBuffers)
            return 0
        }
        let inPtr1: UnsafePointer<Float>? = inputBufferCount > 1
            ? inBuffers[inputBufferOffset + 1].mData.map {
                UnsafePointer($0.assumingMemoryBound(to: Float.self))
            }
            : nil

        // Determine output frame count and layout.
        let outFirst = outBuffers[0]
        let outInterleaved = outBuffers.count == 1
        let outChannels = max(1, Int(outFirst.mNumberChannels))
        let outFrameCount: Int
        if outInterleaved {
            outFrameCount = Int(outFirst.mDataByteSize) / (MemoryLayout<Float>.size * outChannels)
        } else {
            outFrameCount = Int(outFirst.mDataByteSize) / MemoryLayout<Float>.size
        }
        let frames = min(inFrameCount, outFrameCount)

        if writeSilence {
            var peak: Float = 0
            for frame in 0..<frames {
                let (l, r) = Self.readStereo(
                    frame: frame, interleaved: inInterleaved, channels: inChannels,
                    ptr0: inPtr0, ptr1: inPtr1)
                let al = l.isFinite ? abs(l) : 0
                let ar = r.isFinite ? abs(r) : 0
                if al > peak { peak = al }
                if ar > peak { peak = ar }
                // Prime the filter history silently so the transition to mutedWhenTapped
                // starts without a cold-state thump.
                _ = leftStage2.process(leftStage1.process(l.isFinite ? Double(l) : 0))
                _ = rightStage2.process(rightStage1.process(r.isFinite ? Double(r) : 0))
            }
            Self.zeroOutput(outBuffers)
            return peak
        }

        if outInterleaved {
            guard let outPtr = outFirst.mData?.assumingMemoryBound(to: Float.self) else {
                return 0
            }
            var peak: Float = 0
            for frame in 0..<frames {
                let (l, r) = Self.readStereo(
                    frame: frame, interleaved: inInterleaved, channels: inChannels,
                    ptr0: inPtr0, ptr1: inPtr1)
                let al = l.isFinite ? abs(l) : 0
                let ar = r.isFinite ? abs(r) : 0
                if al > peak { peak = al }
                if ar > peak { peak = ar }
                let (outL, outR) = processStereo(left: l, right: r)
                let base = frame * outChannels
                if outChannels == 1 {
                    outPtr[base] = (outL + outR) * 0.5
                } else {
                    outPtr[base] = outL
                    outPtr[base + 1] = outR
                    if outChannels > 2 {
                        for ch in 2..<outChannels {
                            outPtr[base + ch] = 0
                        }
                    }
                }
            }
            if frames < outFrameCount {
                let start = frames * outChannels
                let count = (outFrameCount - frames) * outChannels
                memset(outPtr.advanced(by: start), 0, count * MemoryLayout<Float>.size)
            }
            return peak
        } else {
            let outPtr0 = outBuffers[0].mData?.assumingMemoryBound(to: Float.self)
            let outPtr1 = outBuffers.count > 1
                ? outBuffers[1].mData?.assumingMemoryBound(to: Float.self)
                : nil
            var peak: Float = 0
            for frame in 0..<frames {
                let (l, r) = Self.readStereo(
                    frame: frame, interleaved: inInterleaved, channels: inChannels,
                    ptr0: inPtr0, ptr1: inPtr1)
                let al = l.isFinite ? abs(l) : 0
                let ar = r.isFinite ? abs(r) : 0
                if al > peak { peak = al }
                if ar > peak { peak = ar }
                let (outL, outR) = processStereo(left: l, right: r)
                if outPtr1 == nil {
                    outPtr0?[frame] = (outL + outR) * 0.5
                } else {
                    outPtr0?[frame] = outL
                    outPtr1?[frame] = outR
                }
            }
            if frames < outFrameCount {
                let tailBytes = (outFrameCount - frames) * MemoryLayout<Float>.size
                if let outPtr0 { memset(outPtr0.advanced(by: frames), 0, tailBytes) }
                if let outPtr1 { memset(outPtr1.advanced(by: frames), 0, tailBytes) }
            }
            if outBuffers.count > 2 {
                for idx in 2..<outBuffers.count {
                    if let data = outBuffers[idx].mData {
                        memset(data, 0, Int(outBuffers[idx].mDataByteSize))
                    }
                }
            }
            return peak
        }
    }

    @inline(__always)
    private static func readStereo(
        frame: Int,
        interleaved: Bool,
        channels: Int,
        ptr0: UnsafePointer<Float>,
        ptr1: UnsafePointer<Float>?
    ) -> (Float, Float) {
        if interleaved {
            let base = frame * channels
            let l = ptr0[base]
            let r = channels > 1 ? ptr0[base + 1] : l
            return (l, r)
        } else {
            let l = ptr0[frame]
            let r = ptr1?[frame] ?? l
            return (l, r)
        }
    }

    private static func zeroOutput(_ outBuffers: UnsafeMutableAudioBufferListPointer) {
        for idx in outBuffers.indices {
            if let data = outBuffers[idx].mData {
                memset(data, 0, Int(outBuffers[idx].mDataByteSize))
            }
        }
    }

    @inline(__always)
    private static func clampSample(_ value: Double) -> Float {
        guard value.isFinite else { return 0 }
        return Float(max(-1.0, min(1.0, value)))
    }
}

/// Core Audio process-tap muffle engine (macOS 14.2+).
///
/// Architecture:
/// 1. Creates a private global stereo `CATapDescription` excluding Velora's own
///    process (so Velora's sound cues stay crisp and never feed back).
/// 2. Creates a private aggregate device combining the current default output
///    sub-device (clock + output) with the process tap (input, drift-compensated).
/// 3. Starts `.unmuted` while outputting silence until the first non-zero tapped
///    sample proves macOS System Audio Recording is granted, then flips the tap
///    to `.mutedWhenTapped` and crossfades smoothly into a 4th-order low-pass
///    filter. If TCC denies capture (all zeros), the user's audio is never
///    accidentally muted and Velora falls back seamlessly to `Lower`.
/// 4. Observes default output device switches, device death, and system sleep.
@available(macOS 14.2, *)
final class CoreAudioMuffleController: AudioMuffleControlling {
    /// How long to wait for non-zero audio from the tap before treating silence
    /// (while other apps are still playing) as missing System Audio Recording access.
    private static let audioProbeTimeout: TimeInterval = 0.40
    /// Once access is known, how long a muted tap may deliver only silence
    /// before Velora hands playback back. Handing back silence is inaudible.
    private static let mutedSilenceTimeout: TimeInterval = 1.0
    /// Slight margin past `MuffleLowPassFilter.releaseSeconds` so the fade-back
    /// finishes cleanly before the tap and aggregate device are destroyed.
    private static let fadeOutTeardownDelay: TimeInterval = 0.48
    /// Set after the tap has delivered real audio once. Later takes create the
    /// tap already muted, so playback changes hands once instead of twice.
    private static let verifiedDefaultsKey = "VeloraMuffleSystemAudioVerified"
    private static var systemAudioVerified: Bool {
        get { UserDefaults.standard.bool(forKey: verifiedDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: verifiedDefaultsKey) }
    }

    private enum Mode: Int32 {
        case inactive = 0
        /// Tap is `.unmuted` and RT writes zeros while verifying non-zero audio.
        case probing = 1
        /// Tap is `.mutedWhenTapped` and RT ramps mix toward `1.0`.
        case muffling = 2
        /// Tap is `.mutedWhenTapped` and RT ramps mix toward `0.0` before teardown.
        case releasing = 3
    }

    /// Lock-protected state shared between the control queue and the RT IOProc.
    /// RT uses `try()` and never blocks on the control queue.
    private final class RTState {
        let lock = NSLock()
        var filter = MuffleLowPassFilter()
        var mode: Mode = .inactive
        var inputBufferOffset: Int = 0
        var inputBufferCount: Int = 0
        var signaledAudioObserved = false
    }

    private let controlQueue = DispatchQueue(
        label: "com.velora.audio.muffle",
        qos: .userInitiated)
    private let rt = RTState()

    // Owned exclusively by `controlQueue`.
    private var generation: UInt64 = 0
    private var active = false
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapDescription: CATapDescription?
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var fallbackHandler: (() -> Void)?
    private var probeWorkItem: DispatchWorkItem?
    private var teardownWorkItem: DispatchWorkItem?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var outputAliveListenerBlock: AudioObjectPropertyListenerBlock?
    private var sleepObserver: NSObjectProtocol?

    /// Remember whether this session has already notified Settings about permission.
    private var lastReportedNeedsPermission: Bool?

    deinit {
        stopImmediatelyForTermination()
    }

    func startMuffling(onFallback: @escaping () -> Void) -> Bool {
        controlQueue.async { [weak self] in
            self?.startOnControlQueue(onFallback: onFallback)
        }
        return true
    }

    func stopMuffling() {
        controlQueue.async { [weak self] in
            self?.beginReleaseOnControlQueue()
        }
    }

    func stopImmediatelyForTermination() {
        controlQueue.sync {
            generation &+= 1
            active = false
            fallbackHandler = nil
            cancelPendingWorkLocked()
            teardownPipelineLocked()
        }
    }

    // MARK: - Control queue lifecycle

    private func startOnControlQueue(onFallback: @escaping () -> Void) {
        cancelPendingWorkLocked()
        generation &+= 1
        let runGeneration = generation
        active = true
        fallbackHandler = onFallback

        // Fast path: if the user started a new dictation during the 200 ms fade-out
        // of the previous take, reuse the live tap and smoothly dip right back in!
        if aggregateID != kAudioObjectUnknown, ioProcID != nil {
            rt.lock.lock()
            let currentMode = rt.mode
            if currentMode == .releasing || currentMode == .muffling {
                rt.mode = .muffling
                rt.filter.setTargetMix(1.0)
                rt.lock.unlock()
                veloraLog("Velora: muffle resumed seamlessly on existing tap")
                return
            }
            rt.lock.unlock()
        }

        let startMuted = Self.systemAudioVerified
        guard buildAndStartPipelineLocked(
            startMuted: startMuted, initialMix: 0, runGeneration: runGeneration)
        else {
            triggerFallbackLocked(
                runGeneration: runGeneration,
                reason: "could not create Core Audio muffle tap or aggregate device",
                needsPermission: nil)
            return
        }

        if startMuted {
            scheduleMutedSilenceCheckLocked(runGeneration: runGeneration)
        } else {
            scheduleAudioProbeTimeoutLocked(runGeneration: runGeneration)
        }
    }

    private func beginReleaseOnControlQueue() {
        guard active else { return }
        active = false
        fallbackHandler = nil
        probeWorkItem?.cancel()
        probeWorkItem = nil
        let runGeneration = generation

        rt.lock.lock()
        let wasMuffling = rt.mode == .muffling
        if wasMuffling {
            rt.mode = .releasing
            rt.filter.setTargetMix(0.0)
        } else {
            rt.mode = .inactive
        }
        rt.lock.unlock()

        guard wasMuffling, aggregateID != kAudioObjectUnknown else {
            teardownPipelineLocked()
            return
        }

        teardownWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.active, self.generation == runGeneration else { return }
            self.teardownPipelineLocked()
        }
        teardownWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + Self.fadeOutTeardownDelay, execute: work)
    }

    private func cancelPendingWorkLocked() {
        probeWorkItem?.cancel()
        probeWorkItem = nil
        teardownWorkItem?.cancel()
        teardownWorkItem = nil
    }

    // MARK: - Core Audio pipeline construction

    private func buildAndStartPipelineLocked(
        startMuted: Bool,
        initialMix: Double,
        runGeneration: UInt64
    ) -> Bool {
        teardownPipelineLocked()

        guard let outDev = Self.defaultOutputDeviceID(),
              let outUID = Self.stringProperty(outDev, selector: kAudioDevicePropertyDeviceUID)
        else {
            veloraLog("Velora: muffle skipped — no default output device")
            return false
        }

        let subDeviceInputBuffers = Self.streamBufferCount(
            outDev, scope: kAudioDevicePropertyScopeInput)

        let excluded = Self.currentProcessAudioObjects()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.name = "Velora Audio Muffle"
        description.isPrivate = true
        // Unmuted only until access is first proven, so denied permission never
        // silences the user's audio. Afterwards the tap starts muted: changing
        // the mute behavior of a running tap glitches the output.
        description.muteBehavior = startMuted ? .mutedWhenTapped : .unmuted
        if #available(macOS 26.0, *),
           let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            description.bundleIDs = [bundleID]
        }

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTap)
        guard tapStatus == noErr, newTap != kAudioObjectUnknown else {
            veloraLog("Velora: muffle tap creation failed (\(tapStatus))")
            return false
        }
        tapID = newTap
        tapDescription = description

        guard let tapUID = Self.stringProperty(newTap, selector: kAudioTapPropertyUID),
              Self.isFloat32PCM(
                  newTap, selector: kAudioTapPropertyFormat,
                  scope: kAudioObjectPropertyScopeGlobal)
        else {
            veloraLog("Velora: muffle tap format is not Float32 PCM")
            teardownPipelineLocked()
            return false
        }

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Velora Audio Muffle",
            kAudioAggregateDeviceUIDKey: "com.sushil.velora.muffle.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceClockDeviceKey: outUID,
            kAudioAggregateDeviceSubDeviceListKey: [[
                kAudioSubDeviceUIDKey: outUID,
            ]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]

        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &newAggregate)
        guard aggStatus == noErr, newAggregate != kAudioObjectUnknown else {
            veloraLog("Velora: muffle aggregate device creation failed (\(aggStatus))")
            teardownPipelineLocked()
            return false
        }
        aggregateID = newAggregate
        outputDeviceID = outDev

        // If our own process didn't have a Core Audio object yet when the tap was
        // created, re-resolve it now that we own an aggregate device and exclude it
        // BEFORE starting IO to eliminate any possibility of self-feedback.
        if excluded.isEmpty {
            let refreshed = Self.currentProcessAudioObjects()
            if !refreshed.isEmpty {
                description.processes = refreshed
                _ = Self.applyTapDescription(description, to: newTap)
            }
        }

        let totalAggregateInputBuffers = Self.streamBufferCount(
            newAggregate, scope: kAudioDevicePropertyScopeInput)
        let tapInputBuffers = totalAggregateInputBuffers - subDeviceInputBuffers
        let aggOutputBuffers = Self.streamBufferCount(
            newAggregate, scope: kAudioDevicePropertyScopeOutput)
        guard tapInputBuffers > 0, aggOutputBuffers > 0,
              Self.isFloat32PCM(
                  newAggregate, selector: kAudioDevicePropertyStreamFormat,
                  scope: kAudioDevicePropertyScopeOutput) else {
            veloraLog(
                "Velora: muffle aggregate stream layout unusable (in=\(totalAggregateInputBuffers) subIn=\(subDeviceInputBuffers) out=\(aggOutputBuffers))")
            teardownPipelineLocked()
            return false
        }

        let sampleRate = Self.nominalSampleRate(newAggregate)
            ?? Self.nominalSampleRate(outDev)
            ?? 48_000

        rt.lock.lock()
        rt.filter.reconfigure(sampleRate: sampleRate)
        rt.filter.reset(
            mix: initialMix, target: startMuted ? 1.0 : 0.0, fadeIn: startMuted)
        rt.inputBufferOffset = subDeviceInputBuffers
        rt.inputBufferCount = tapInputBuffers
        rt.mode = startMuted ? .muffling : .probing
        rt.signaledAudioObserved = false
        rt.lock.unlock()

        var proc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(
            &proc, newAggregate, nil
        ) { [weak self] _, inInputData, _, outOutputData, _ in
            self?.handleIO(
                inputData: inInputData,
                outputData: outOutputData,
                runGeneration: runGeneration)
        }
        guard procStatus == noErr, let proc else {
            veloraLog("Velora: muffle IOProc creation failed (\(procStatus))")
            teardownPipelineLocked()
            return false
        }
        ioProcID = proc

        let startStatus = AudioDeviceStart(newAggregate, proc)
        guard startStatus == noErr else {
            veloraLog("Velora: muffle AudioDeviceStart failed (\(startStatus))")
            teardownPipelineLocked()
            return false
        }

        installRouteAndSleepObserversLocked(outputDevice: outDev, runGeneration: runGeneration)
        return true
    }

    private func teardownPipelineLocked() {
        removeRouteAndSleepObserversLocked()

        rt.lock.lock()
        rt.mode = .inactive
        rt.signaledAudioObserved = false
        rt.filter.reset(mix: 0, target: 0)
        rt.lock.unlock()

        if aggregateID != kAudioObjectUnknown, let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        tapDescription = nil
        outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - Realtime IOProc

    private func handleIO(
        inputData: UnsafePointer<AudioBufferList>,
        outputData: UnsafeMutablePointer<AudioBufferList>,
        runGeneration: UInt64
    ) {
        guard rt.lock.try() else {
            let outBuffers = UnsafeMutableAudioBufferListPointer(outputData)
            for idx in outBuffers.indices {
                if let data = outBuffers[idx].mData {
                    memset(data, 0, Int(outBuffers[idx].mDataByteSize))
                }
            }
            return
        }

        let mode = rt.mode
        let writeSilence = (mode == .inactive || mode == .probing)
        let peak = rt.filter.processBuffers(
            inputList: inputData,
            inputBufferOffset: rt.inputBufferOffset,
            inputBufferCount: rt.inputBufferCount,
            outputList: outputData,
            writeSilence: writeSilence)

        var shouldEngageMuffle = false
        if !rt.signaledAudioObserved, peak > 1e-6 {
            rt.signaledAudioObserved = true
            shouldEngageMuffle = mode == .probing
        }
        rt.lock.unlock()

        if shouldEngageMuffle {
            controlQueue.async { [weak self] in
                self?.engageMuffleAfterProbeLocked(runGeneration: runGeneration)
            }
        }
    }

    private func engageMuffleAfterProbeLocked(runGeneration: UInt64) {
        guard active, generation == runGeneration,
              tapID != kAudioObjectUnknown,
              let description = tapDescription
        else { return }

        probeWorkItem?.cancel()
        probeWorkItem = nil

        // Switch RT to the muffle sweep just before muting the tapped streams,
        // and fade our output in so the handoff has no hard edge.
        rt.lock.lock()
        rt.mode = .muffling
        rt.filter.setTargetMix(1.0)
        rt.filter.startFadeIn()
        rt.lock.unlock()

        description.muteBehavior = .mutedWhenTapped
        guard Self.applyTapDescription(description, to: tapID) else {
            triggerFallbackLocked(
                runGeneration: runGeneration,
                reason: "could not switch tap to mutedWhenTapped",
                needsPermission: nil)
            return
        }

        Self.systemAudioVerified = true
        publishPermissionState(needsPermission: false)
        veloraLog("Velora: muffle active (system audio observed)")
    }

    /// A muted tap that never delivers audio is either a quiet source (a paused
    /// video still holding its stream) or revoked access. Either way, hand
    /// playback back without falling back to Lower: the handoff is silent.
    private func scheduleMutedSilenceCheckLocked(runGeneration: UInt64) {
        probeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.generation == runGeneration else { return }
            self.rt.lock.lock()
            let observed = self.rt.signaledAudioObserved
            self.rt.lock.unlock()
            guard !observed else {
                self.publishPermissionState(needsPermission: false)
                return
            }
            veloraLog("Velora: muffle released — the tap stayed silent")
            self.active = false
            self.fallbackHandler = nil
            self.teardownPipelineLocked()
        }
        probeWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + Self.mutedSilenceTimeout, execute: work)
    }

    private func scheduleAudioProbeTimeoutLocked(runGeneration: UInt64) {
        probeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.generation == runGeneration else { return }
            self.rt.lock.lock()
            let stillProbing = self.rt.mode == .probing
            self.rt.lock.unlock()
            guard stillProbing else { return }

            // A browser keeps its stream open, writing zeros, while a video is
            // paused, so silence alone does not prove missing access. Only a
            // dedicated player (Music, Spotify) playing is strong enough.
            let snapshot = MediaPlaybackSystem.snapshot()
            if !snapshot.playing.isEmpty {
                self.triggerFallbackLocked(
                    runGeneration: runGeneration,
                    reason: "tap delivered silence while a player was playing (System Audio Recording permission likely off)",
                    needsPermission: true)
            } else {
                // Nothing audible to muffle; the tap was never muted, so
                // releasing it changes nothing the user can hear.
                veloraLog("Velora: muffle released — no audible playback")
                self.active = false
                self.fallbackHandler = nil
                self.teardownPipelineLocked()
            }
        }
        probeWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + Self.audioProbeTimeout, execute: work)
    }

    private func triggerFallbackLocked(
        runGeneration: UInt64,
        reason: String,
        needsPermission: Bool?
    ) {
        guard active, generation == runGeneration else { return }
        veloraLog("Velora: muffle falling back to Lower — \(reason)")
        let callback = fallbackHandler
        active = false
        fallbackHandler = nil
        cancelPendingWorkLocked()
        teardownPipelineLocked()
        if let needsPermission {
            publishPermissionState(needsPermission: needsPermission)
        }
        if let callback {
            DispatchQueue.main.async { callback() }
        }
    }

    private func publishPermissionState(needsPermission: Bool) {
        guard lastReportedNeedsPermission != needsPermission else { return }
        lastReportedNeedsPermission = needsPermission
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .veloraMufflePermissionStateChanged,
                object: nil,
                userInfo: ["needsPermission": needsPermission])
        }
    }

    // MARK: - Hardware route changes & sleep/wake

    private func installRouteAndSleepObserversLocked(
        outputDevice: AudioObjectID,
        runGeneration: UInt64
    ) {
        removeRouteAndSleepObserversLocked()

        var defaultOutAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let defaultOutBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRouteChangeOnControlQueue(runGeneration: runGeneration)
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddress,
            controlQueue,
            defaultOutBlock
        ) == noErr {
            defaultOutputListenerBlock = defaultOutBlock
        }

        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let aliveBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRouteChangeOnControlQueue(runGeneration: runGeneration)
        }
        if AudioObjectAddPropertyListenerBlock(
            outputDevice,
            &aliveAddress,
            controlQueue,
            aliveBlock
        ) == noErr {
            outputAliveListenerBlock = aliveBlock
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.controlQueue.async { [weak self] in
                guard let self, self.active else { return }
                veloraLog("Velora: releasing muffle tap before system sleep")
                self.active = false
                self.fallbackHandler = nil
                self.cancelPendingWorkLocked()
                self.teardownPipelineLocked()
            }
        }
    }

    private func removeRouteAndSleepObserversLocked() {
        if let block = defaultOutputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
            defaultOutputListenerBlock = nil
        }
        if let block = outputAliveListenerBlock, outputDeviceID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                outputDeviceID, &addr, controlQueue, block)
            outputAliveListenerBlock = nil
        }
        if let observer = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            sleepObserver = nil
        }
    }

    private func handleRouteChangeOnControlQueue(runGeneration: UInt64) {
        guard active, generation == runGeneration else { return }
        let newDefault = Self.defaultOutputDeviceID()
        let oldAlive = outputDeviceID != kAudioObjectUnknown && Self.deviceIsAlive(outputDeviceID)
        // Ignore spurious notifications when the same healthy output is still default.
        if let newDefault, newDefault == outputDeviceID, oldAlive { return }

        // If the output switched onto a shared Bluetooth headset that is also
        // the active input, yield to Lower instead of running a tap on HFP.
        if let newDefault, Self.isSharedBluetoothHeadset(outputDevice: newDefault) {
            triggerFallbackLocked(
                runGeneration: runGeneration,
                reason: "output switched to shared Bluetooth headset",
                needsPermission: nil)
            return
        }

        veloraLog("Velora: output device changed during muffle; rebuilding pipeline")
        rt.lock.lock()
        let wasMuffling = rt.mode == .muffling
        rt.lock.unlock()

        guard buildAndStartPipelineLocked(
            startMuted: wasMuffling,
            initialMix: wasMuffling ? 1.0 : 0.0,
            runGeneration: runGeneration)
        else {
            triggerFallbackLocked(
                runGeneration: runGeneration,
                reason: "output route changed to an incompatible device",
                needsPermission: nil)
            return
        }
        if !wasMuffling {
            scheduleAudioProbeTimeoutLocked(runGeneration: runGeneration)
        }
    }

    // MARK: - Core Audio helpers

    private static func applyTapDescription(
        _ description: CATapDescription, to tapID: AudioObjectID
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var ref: Unmanaged<CATapDescription>? = Unmanaged.passUnretained(description)
        let status = withUnsafeMutablePointer(to: &ref) {
            AudioObjectSetPropertyData(
                tapID, &address, 0, nil,
                UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size), $0)
        }
        return status == noErr
    }

    private static func defaultOutputDeviceID() -> AudioObjectID? {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id
        ) == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    private static func isSharedBluetoothHeadset(outputDevice: AudioObjectID) -> Bool {
        let micUID = AppConfig.shared.inputDeviceUID ?? AudioInputDevices.systemDefaultUID()
        guard let micUID,
              let mic = AudioInputDevices.current().first(where: { $0.uid == micUID })
        else { return false }
        if mic.id == outputDevice { return true }
        return mic.isBluetooth && AudioTransport.isBluetooth(AudioInputDevices.transport(of: outputDevice))
    }

    private static func deviceIsAlive(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr
            && alive != 0
    }

    private static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate >= 8_000 else { return nil }
        return rate
    }

    private static func streamBufferCount(
        _ device: AudioObjectID, scope: AudioObjectPropertyScope
    ) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr
        else { return 0 }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        return Int(list.pointee.mNumberBuffers)
    }

    private static func isFloat32PCM(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &format) == noErr
        else { return false }
        return format.mFormatID == kAudioFormatLinearPCM
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && format.mBitsPerChannel == 32
    }

    private static func stringProperty(
        _ object: AudioObjectID, selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }

    private static func currentProcessAudioObjects() -> [AudioObjectID] {
        var found = Set<AudioObjectID>()
        var pid = ProcessInfo.processInfo.processIdentifier

        var translateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var translated = AudioObjectID(kAudioObjectUnknown)
        var translatedSize = UInt32(MemoryLayout<AudioObjectID>.size)
        if AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &translateAddr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &translatedSize,
            &translated
        ) == noErr, translated != kAudioObjectUnknown {
            found.insert(translated)
        }

        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        if AudioObjectGetPropertyDataSize(system, &listAddr, 0, nil, &size) == noErr, size > 0 {
            var objects = [AudioObjectID](
                repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(system, &listAddr, 0, nil, &size, &objects) == noErr {
                for object in objects {
                    var pidAddr = AudioObjectPropertyAddress(
                        mSelector: kAudioProcessPropertyPID,
                        mScope: kAudioObjectPropertyScopeGlobal,
                        mElement: kAudioObjectPropertyElementMain)
                    var value: pid_t = 0
                    var valueSize = UInt32(MemoryLayout<pid_t>.size)
                    if AudioObjectGetPropertyData(
                        object, &pidAddr, 0, nil, &valueSize, &value
                    ) == noErr, value == pid {
                        found.insert(object)
                    }
                }
            }
        }
        return Array(found)
    }
}

/// Fallback implementation for macOS 14.0–14.1 (and selftests that don't want hardware taps).
final class UnavailableAudioMuffleController: AudioMuffleControlling {
    func startMuffling(onFallback: @escaping () -> Void) -> Bool { false }
    func stopMuffling() {}
    func stopImmediatelyForTermination() {}
}

enum AudioMuffleFactory {
    static func makeDefault() -> AudioMuffleControlling {
        if #available(macOS 14.2, *) {
            return CoreAudioMuffleController()
        }
        return UnavailableAudioMuffleController()
    }
}
