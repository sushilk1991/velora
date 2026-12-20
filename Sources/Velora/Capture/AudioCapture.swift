import AVFoundation
import Foundation

/// Narrow seam around the hardware source so AudioCapture's asynchronous
/// start/stop ownership can be regression-tested without opening a microphone.
protocol MicrophoneStreamCapturing: AnyObject {
    /// `recoversLostInput` is asked when the take's device disappears: true
    /// moves the take to another device, false reports the loss.
    func start(
        persistedUID: String?,
        recoversLostInput: @escaping () -> Bool,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onFailure: @escaping (String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    )
    func stop(completion: @escaping () -> Void)
    /// The device the live session is open on, when the source knows.
    var currentDevice: MicrophoneDevice? { get }
    /// Replace the input without ending the take.
    func switchInput(
        to uid: String,
        completion: @escaping (Result<MicrophoneDevice, Error>) -> Void
    )
}

extension MicrophoneStreamCapturing {
    /// Test sources have no device identity and cannot switch inputs.
    var currentDevice: MicrophoneDevice? { nil }
    func switchInput(
        to uid: String,
        completion: @escaping (Result<MicrophoneDevice, Error>) -> Void
    ) {
        completion(.failure(MicrophoneStreamCapture.CaptureError.noDevice))
    }
}

extension MicrophoneStreamCapture: MicrophoneStreamCapturing {}

/// How loud one finished take was, measured on the 16 kHz mono stream the
/// engine receives. An empty final reads it to tell a dead mic from a
/// failed decode.
struct CaptureTakeLevel: Equatable {
    /// Loudest sample, 0...1 of full scale.
    let peak: Float
    /// RMS of the loudest ~50 ms chunk sent to the engine.
    let loudestChunkRMS: Float
}

/// Microphone capture: a directly selected AVCaptureDevice converted to 16 kHz mono
/// Float32, delivered as ~50 ms chunks (800 samples / 3200 bytes) for the
/// engine, plus normalized RMS levels for the HUD waveform.
///
/// Chunk callbacks fire on a private serial queue (callers forward to their
/// own queue); level callbacks are delivered on the main queue.
final class AudioCapture {
    enum StartError: LocalizedError {
        case noPCM

        var errorDescription: String? {
            "The selected microphone started but delivered no audio"
        }
    }

    /// Output format required by the engine (docs/ARCHITECTURE.md).
    static let sampleRate: Double = 16_000
    /// ~50 ms at 16 kHz.
    static let chunkFrames = 800

    private let source: any MicrophoneStreamCapturing
    private let scheduleStartupCheck: (TimeInterval, DispatchWorkItem) -> Void
    private(set) var isRunning = false
    /// The microphone the active capture session resolved to, when known.
    var currentDevice: MicrophoneDevice? { source.currentDevice }
    private var isStarting = false
    private var startupTimeout: DispatchWorkItem?
    /// Identifies the start that owns the handlers currently installed below.
    /// A stale stop completion must never tear down a newer recording.
    private var generation: UInt64 = 0
    private let generationLock = NSLock()
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    /// Called (main queue) when the directly selected capture device stops or
    /// disappears mid-recording.
    var onDeviceLost: ((String) -> Void)?

    /// All pending-buffer state below is confined to `bufferQueue`: the tap
    /// callback (audio thread) hops onto it to accumulate/emit, and `stop()`
    /// drains it synchronously — no concurrent Array mutation.
    private let bufferQueue = DispatchQueue(label: "com.velora.capture.buffer")
    private var pending: [Float] = []
    private var chunkHandler: ((Data) -> Void)?
    private var levelHandler: (([Float]) -> Void)?
    private var maxSamples: Int?
    private var receivedSamples = 0
    private var limitReached = false
    private var limitHandler: (() -> Void)?
    private var takePeak: Float = 0
    private var takeLoudestChunkRMS: Float = 0
    /// Consecutive seconds of exact digital silence in this take. A lid-closed
    /// built-in microphone, or a muted interface, delivers zeros rather than a
    /// quiet room; only this counter can tell the caller that.
    private var zeroRunSeconds: TimeInterval = 0
    private var zeroRunReported = false
    /// Whether this take has delivered any non-silent audio. A pause after
    /// speech is never a dead input, so the rescue is leading-silence only.
    private var heardSound = false

    /// FFT window fed the spectrum analyzer; a ~1024-sample rolling buffer with
    /// a short hop so the HUD updates ~30x/s (lively) instead of ~10x/s.
    private let spectrum = SpectrumAnalyzer(fftSize: 1024, bandCount: WaveformLevelStore.halfCount, sampleRate: AudioCapture.sampleRate)
    private static let spectrumWindow = 1024
    private static let spectrumHop = 512  // ~32 ms at 16 kHz
    private var spectrumBuffer: [Float] = []
    private var sinceLastSpectrum = 0

    init(
        source: any MicrophoneStreamCapturing = MicrophoneStreamCapture(),
        scheduleStartupCheck: @escaping (TimeInterval, DispatchWorkItem) -> Void = {
            delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.source = source
        self.scheduleStartupCheck = scheduleStartupCheck
    }

    /// Starts capture. `onChunk` receives raw Float32 LE PCM (~50 ms each);
    /// `onLevel` receives a frequency spectrum (0…1 per band, main queue) for
    /// the HUD waveform, roughly every 32 ms. `recoversLostInput` is asked on
    /// the main queue when the microphone disconnects mid-take: true keeps
    /// the take recording on another device, false reports `onDeviceLost`.
    func start(
        onChunk: @escaping (Data) -> Void,
        onLevel: @escaping ([Float]) -> Void,
        maxRecordingSeconds: Double? = nil,
        onLimit: (() -> Void)? = nil,
        recoversLostInput: @escaping () -> Bool = { false },
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard !isRunning, !isStarting else {
            DispatchQueue.main.async { completion(.success(())) }
            return
        }
        let requestedGeneration = nextGeneration()
        isStarting = true
        startupTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isCurrentGeneration(requestedGeneration),
                  self.isStarting else { return }
            self.startupTimeout = nil
            self.isStarting = false
            self.clearBuffers()
            self.source.stop {}
            completion(.failure(StartError.noPCM))
        }
        startupTimeout = timeout
        scheduleStartupCheck(5, timeout)

        bufferQueue.sync {
            pending.removeAll(keepingCapacity: true)
            spectrumBuffer.removeAll(keepingCapacity: true)
            sinceLastSpectrum = 0
            chunkHandler = onChunk
            levelHandler = onLevel
            maxSamples = maxRecordingSeconds.map { max(1, Int($0 * Self.sampleRate)) }
            receivedSamples = 0
            limitReached = false
            limitHandler = onLimit
            takePeak = 0
            takeLoudestChunkRMS = 0
            zeroRunSeconds = 0
            zeroRunReported = false
            heardSound = false
        }
        source.start(
            persistedUID: AppConfig.shared.inputDeviceUID,
            recoversLostInput: recoversLostInput,
            onBuffer: { [weak self] buffer in
                self?.convertAndAccumulate(
                    buffer, generation: requestedGeneration,
                    startupCompletion: completion)
            },
            onFailure: { [weak self] message in
                guard let self, self.isCurrentGeneration(requestedGeneration) else { return }
                self.onDeviceLost?(message)
            }
        ) { [weak self] result in
            guard let self,
                  self.isCurrentGeneration(requestedGeneration),
                  self.isStarting else { return }
            switch result {
            case .success:
                // A running AVCaptureSession is not readiness. The first
                // converted PCM buffer completes startup below.
                return
            case .failure:
                self.startupTimeout?.cancel()
                self.startupTimeout = nil
                self.isStarting = false
                self.clearBuffers()
                completion(result)
            }
        }
    }

    /// Stops capture and tears down the tap. Safe to call when not running.
    ///
    /// Synchronously drains the buffer queue: already-queued tap callbacks
    /// run first, then the partial tail chunk (< 50 ms) is flushed to the
    /// chunk handler as-is — so the last syllable reaches the engine before
    /// the caller sends `stop`.
    func stop(completion: @escaping () -> Void = {}) {
        guard isRunning || isStarting else {
            DispatchQueue.main.async(execute: completion)
            return
        }
        isRunning = false
        isStarting = false
        startupTimeout?.cancel()
        startupTimeout = nil
        let stoppedGeneration = currentGeneration()
        source.stop { [weak self] in
            guard let self else { completion(); return }
            // Starting again is allowed before AVCaptureSession finishes its
            // blocking teardown. In that case this is an old completion: the
            // new session owns the converter, buffers, and callbacks.
            guard self.isCurrentGeneration(stoppedGeneration) else {
                completion()
                return
            }
            self.converter = nil
            self.converterInputFormat = nil
            self.bufferQueue.sync {
                if !self.pending.isEmpty, let handler = self.chunkHandler {
                    let data = self.pending.withUnsafeBufferPointer { Data(buffer: $0) }
                    handler(data)
                }
                self.pending.removeAll()
                self.spectrumBuffer.removeAll()
                self.chunkHandler = nil
                self.levelHandler = nil
                self.limitHandler = nil
            }
            completion()
        }
    }

    /// The last finished take's level. Nil before any take, while a take is
    /// starting or running (its numbers are not final), and when no audio
    /// arrived at all.
    var lastTakeLevel: CaptureTakeLevel? {
        guard !isRunning, !isStarting else {
            return nil
        }

        return bufferQueue.sync {
            guard receivedSamples > 0 else {
                return nil
            }
            return CaptureTakeLevel(peak: takePeak, loudestChunkRMS: takeLoudestChunkRMS)
        }
    }

    /// Called on the main queue once per take, the first time exact-zero audio
    /// lasts `DeadInputRescue.silenceThreshold`. The owner decides what to do:
    /// capture can see silence, not a lid.
    var onExactZeroRun: ((TimeInterval) -> Void)?
    /// The device the running session is open on, when the source reports one.
    var device: MicrophoneDevice? { source.currentDevice }

    /// Swaps the input for the rest of this take. Buffers keep arriving on the
    /// same callbacks, so the take's chunk grid and identity do not change.
    func replaceInput(to uid: String, completion: @escaping (Bool) -> Void) {
        guard isRunning else {
            completion(false)
            return
        }
        source.switchInput(to: uid) { result in
            switch result {
            case .success: completion(true)
            case .failure: completion(false)
            }
        }
    }

    private func clearBuffers() {
        bufferQueue.sync {
            pending.removeAll()
            spectrumBuffer.removeAll()
            chunkHandler = nil
            levelHandler = nil
            limitHandler = nil
        }
    }

    /// Converts on AVCapture's serial sample queue, then copies Float32 data
    /// before handing it to Velora's existing accumulation queue.
    private func convertAndAccumulate(
        _ buffer: AVAudioPCMBuffer,
        generation requestedGeneration: UInt64,
        startupCompletion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard isCurrentGeneration(requestedGeneration) else { return }
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate, channels: 1, interleaved: false)
        else { return }
        let inFormat = buffer.format
        if converter == nil || converterInputFormat != inFormat {
            converter = AVAudioConverter(from: inFormat, to: outFormat)
            // Mix every input channel into mono. The default channel map keeps
            // only channel 1, so a USB webcam that carries its mic on channel
            // 2 recorded pure silence.
            converter?.downmix = true
            converterInputFormat = inFormat
        }
        guard let converter else {
            DispatchQueue.main.async { [weak self] in
                self?.onDeviceLost?("Microphone audio could not be converted")
            }
            return
        }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else {
            return
        }
        var fed = false
        var conversionError: NSError?
        converter.convert(to: out, error: &conversionError) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil,
              let channel = out.floatChannelData?[0], out.frameLength > 0 else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        // Commit every converted buffer before any main-queue readiness or
        // stop transition can run. MicrophoneStreamCapture drains its sample
        // queue before stop completion, so AudioCapture's later bufferQueue
        // drain now necessarily includes every conversion already delivered.
        bufferQueue.async { [weak self] in
            guard let self, self.isCurrentGeneration(requestedGeneration) else { return }
            self.accumulate(samples)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentGeneration(requestedGeneration),
                      self.isStarting else { return }
                self.startupTimeout?.cancel()
                self.startupTimeout = nil
                self.isStarting = false
                self.isRunning = true
                startupCompletion(.success(()))
            }
        }
    }

    private func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    private func isCurrentGeneration(_ value: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == value
    }

    // MARK: - Buffer accumulation (bufferQueue only)

    /// Appends converted samples, emits fixed ~50 ms chunks to the engine, and
    /// emits a frequency spectrum for the HUD on a short (~32 ms) hop.
    private func accumulate(_ samples: [Float]) {
        guard chunkHandler != nil, !limitReached else { return }
        // Cap PCM before it reaches the socket queue. A blocked writer cannot
        // make the queued audio exceed the user's recording limit.
        let allowed = maxSamples.map { max(0, $0 - receivedSamples) } ?? samples.count
        let accepted = samples.prefix(allowed)
        receivedSamples += accepted.count
        // Take level: loudest sample, and the loudest chunk's RMS on the same
        // 50 ms grid the engine's speech tracker uses.
        for sample in accepted {
            takePeak = max(takePeak, abs(sample))
        }
        pending.append(contentsOf: accepted)
        while pending.count >= Self.chunkFrames {
            let chunk = Array(pending.prefix(Self.chunkFrames))
            pending.removeFirst(Self.chunkFrames)
            let power = chunk.reduce(Float(0)) { $0 + $1 * $1 }
            takeLoudestChunkRMS = max(
                takeLoudestChunkRMS, (power / Float(chunk.count)).squareRoot())
            // Same digital-silence line the meeting capture uses, so a silent
            // dictation and a silent meeting track agree about what "nothing"
            // means.
            let chunkPeak = chunk.reduce(Float(0)) { max($0, abs($1)) }
            if MeetingPCMLevel.isSilent(chunkPeak) {
                zeroRunSeconds += Double(chunk.count) / Self.sampleRate
            } else {
                zeroRunSeconds = 0
                if !heardSound {
                    heardSound = true
                    BluetoothStereoHFPController.shared.notifyLiveInputArrived()
                }
            }
            let data = chunk.withUnsafeBufferPointer { Data(buffer: $0) }
            chunkHandler?(data)
        }

        // Leading silence only: once the take has carried sound, a pause is a
        // pause, not a hardware-disconnected microphone.
        if !zeroRunReported, !heardSound,
           zeroRunSeconds >= DeadInputRescue.silenceThreshold {
            zeroRunReported = true
            let seconds = zeroRunSeconds
            DispatchQueue.main.async { [weak self] in
                self?.onExactZeroRun?(seconds)
            }
        }

        // Send a partial final chunk when the limit falls between 50 ms
        // chunks, then ask the main queue to stop the microphone once.
        if let maxSamples, receivedSamples >= maxSamples {
            if !pending.isEmpty {
                let data = pending.withUnsafeBufferPointer { Data(buffer: $0) }
                pending.removeAll()
                chunkHandler?(data)
            }
            limitReached = true
            if let limitHandler {
                DispatchQueue.main.async(execute: limitHandler)
            }
        }

        // Rolling FFT window for the HUD waveform: keep the last ~1024 samples,
        // recompute the spectrum every ~512 samples so the bars react to pitch
        // and loudness ~30x/s.
        spectrumBuffer.append(contentsOf: accepted)
        if spectrumBuffer.count > Self.spectrumWindow {
            spectrumBuffer.removeFirst(spectrumBuffer.count - Self.spectrumWindow)
        }
        sinceLastSpectrum += accepted.count
        if sinceLastSpectrum >= Self.spectrumHop, spectrumBuffer.count >= Self.spectrumWindow / 2 {
            sinceLastSpectrum = 0
            let bands = spectrum.process(spectrumBuffer)
            if let onLevel = levelHandler {
                DispatchQueue.main.async { onLevel(bands) }
            }
        }
    }
}
