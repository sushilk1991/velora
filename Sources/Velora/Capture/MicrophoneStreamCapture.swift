import AVFoundation
import CoreMedia
import Foundation

/// A direct, audio-only microphone source. Sample callbacks are serialized on
/// a private queue and contain copied PCM whose lifetime extends through the
/// callback. Failure callbacks are delivered once on the main queue.
final class MicrophoneStreamCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum CaptureError: LocalizedError {
        case noDevice
        case cannotAddInput
        case cannotAddOutput
        case sessionDidNotStart

        var errorDescription: String? {
            switch self {
            case .noDevice: return "No microphone available"
            case .cannotAddInput: return "The selected microphone could not be opened"
            case .cannotAddOutput: return "Microphone PCM output could not be configured"
            case .sessionDidNotStart: return "Microphone capture did not start"
            }
        }
    }

    private let sampleQueue = DispatchQueue(
        label: "com.velora.capture.microphone", qos: .userInitiated)
    /// AVCaptureSession start/stop are documented blocking operations. Keep
    /// their full lifecycle off AppKit's main thread so a Bluetooth route
    /// negotiation cannot freeze the hotkey or HUD.
    private let lifecycleQueue = DispatchQueue(
        label: "com.velora.capture.microphone.lifecycle", qos: .userInitiated)
    private let stateLock = NSLock()
    /// lifecycleQueue only: that queue builds, swaps and releases them. Other
    /// queues ask `input` under `stateLock` whether a session exists.
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var selectedUID: String?
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var onFailure: ((String) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var failureReported = false
    private var stopping = false
    private var generation: UInt64 = 0

    /// The device a running session was opened on. Readers that must reason
    /// about *which* microphone is recording (the dead-input rescue) use it
    /// instead of guessing from the settings.
    private var resolvedDevice: MicrophoneDevice?
    /// The take was started on System Default, so it may follow the system
    /// default when it moves. An explicit choice never moves mid-take.
    private var followsSystemDefault = false
    /// The Settings choice this take was started with. A take whose device
    /// disappears re-resolves through the same ladder a new take would use.
    private var chosenUID: String?
    /// Whether a session exists and whether a swap is moving it. Under
    /// `stateLock`.
    private var input = LiveInputState()
    /// Asked on the main queue when the take's device disappears: may the
    /// rest of the take be recorded from another one? Set per start.
    private var recoversLostInput: () -> Bool = { false }
    /// The running session's device, safe to read from any queue.
    var currentDevice: MicrophoneDevice? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return resolvedDevice
    }

    static func describe(_ device: AVCaptureDevice) -> MicrophoneDevice {
        MicrophoneDevice(
            uid: device.uniqueID,
            name: device.localizedName,
            isBuiltIn: AudioTransport.isBuiltIn(device.transportType),
            isBluetooth: AudioTransport.isBluetooth(device.transportType))
    }

    /// The resolve ladder over the devices AVFoundation can see right now.
    /// `chosenUID` comes from the caller so the start path and the tests agree
    /// on which choice is being resolved.
    static func resolveCandidate(
        chosenUID: String?, config: AppConfig = .shared
    ) -> (device: AVCaptureDevice, resolution: MicrophoneResolution)? {
        let devices = connectedMicrophones()
        guard let resolution = MicrophoneSelection.resolve(
            ladder(chosenUID: chosenUID, devices: devices, config: config)),
              let device = devices.first(where: { $0.uniqueID == resolution.uid })
        else { return nil }
        return (device, resolution)
    }

    private static func connectedMicrophones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    /// The ladder over a device list. A start and a mid-take recovery resolve
    /// the same saved preferences the same way.
    private static func ladder(
        chosenUID: String?, devices: [AVCaptureDevice], config: AppConfig = .shared
    ) -> MicrophoneSelection.Ladder {
        MicrophoneSelection.Ladder(
            chosenUID: chosenUID,
            systemDefaultUID: AVCaptureDevice.default(for: .audio)?.uniqueID,
            lastUsedUID: config.inputDeviceLastUID,
            recentUIDs: config.recentInputDeviceUIDs,
            excludedUIDs: config.excludedInputDeviceUIDs,
            connectedUIDs: devices.map(\.uniqueID),
            bluetoothUIDs: devices
                .filter { AudioTransport.isBluetooth($0.transportType) }
                .map(\.uniqueID))
    }

    /// `recoversLostInput` opts this take into moving to another device when
    /// its own disconnects. Off unless the owner asks: buffers from the second
    /// device arrive in that device's format, a few hundred milliseconds after
    /// the first one stopped.
    func start(
        persistedUID: String?,
        recoversLostInput: @escaping () -> Bool = { false },
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onFailure: @escaping (String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        stateLock.lock()
        generation &+= 1
        let requestedGeneration = generation
        stopping = true
        stateLock.unlock()

        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.teardownSession()
            guard self.generationMatches(requestedGeneration) else { return }

            do {
                // Resolve through the ladder, then let a moving route settle
                // before binding: a Bluetooth headset needs a few hundred
                // milliseconds to reach its two-way route, and binding during
                // the switch records the wrong device or digital silence.
                let resolveCandidate = { Self.resolveCandidate(chosenUID: persistedUID) }
                guard let initial = resolveCandidate() else { throw CaptureError.noDevice }
                let initialDesc = Self.describe(initial.device)
                let alreadyWarm = initialDesc.isBluetooth
                    && BluetoothInputKeeper.shared.isHoldingWarm(uid: initialDesc.uid)
                let plan = MicrophoneRouteSettle.plan(
                    isBluetooth: initialDesc.isBluetooth && !alreadyWarm,
                    // The process-wide listener, not a per-session one: a
                    // headset connected while idle has to count too, and the
                    // session observers do not exist between dictations.
                    deviceListChangedAt: AudioInputDevices.lastDeviceListChangeUptime,
                    now: ProcessInfo.processInfo.systemUptime)
                if initialDesc.isBluetooth {
                    BluetoothInputKeeper.shared.beginRecording(device: initialDesc)
                }
                guard let chosen = self.settleRoute(
                    plan: plan, initial: initial,
                    generation: requestedGeneration, resolve: resolveCandidate)
                else { return }
                let device = chosen.device
                let uid = device.uniqueID
                veloraLog(
                    "Velora: mic resolved by \(chosen.resolution.step.label) → "
                        + "\(device.localizedName)")

                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                let session = AVCaptureSession()
                session.beginConfiguration()
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    throw CaptureError.cannotAddInput
                }
                session.addInput(input)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    throw CaptureError.cannotAddOutput
                }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: self.sampleQueue)
                session.commitConfiguration()

                self.stateLock.lock()
                guard self.generation == requestedGeneration else {
                    self.stateLock.unlock()
                    output.setSampleBufferDelegate(nil, queue: nil)
                    return
                }
                self.onBuffer = onBuffer
                self.onFailure = onFailure
                self.selectedUID = uid
                let explicitChoice = MicrophoneSelection.Ladder.identity(persistedUID ?? "")
                self.followsSystemDefault = explicitChoice == nil
                self.chosenUID = explicitChoice
                self.recoversLostInput = recoversLostInput
                self.input.forgetSwap()
                self.input.sessionInstalled()
                self.failureReported = false
                self.stopping = false
                self.stateLock.unlock()
                self.session = session
                self.output = output
                self.installObservers(for: session)
                AudioInputDevices.beginObserving()

                guard self.generationIsCurrent(requestedGeneration) else {
                    self.teardownSession()
                    return
                }
                session.startRunning()
                guard self.generationIsCurrent(requestedGeneration) else {
                    self.teardownSession()
                    return
                }
                guard session.isRunning else { throw CaptureError.sessionDidNotStart }
                let resolved = Self.describe(device)
                self.stateLock.lock()
                if self.generation == requestedGeneration {
                    self.resolvedDevice = resolved
                }
                self.stateLock.unlock()
                veloraLog("Velora: capturing from \(resolved.name) [\(resolved.uid)]")
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.generationIsCurrent(requestedGeneration) else { return }
                    // Only a start that actually delivered a session teaches the
                    // ladder which device works, and only once the take is
                    // confirmed: a failed or superseded start must not become
                    // "last used". Written on the main queue because it is app
                    // state; the capture queue has no business doing it.
                    AppConfig.shared.inputDeviceLastUID = resolved.uid
                    completion(.success(()))
                }
            } catch {
                self.teardownSession()
                self.finishStartFailure(
                    error, generation: requestedGeneration, completion: completion)
            }
        }
    }

    /// Stops new delivery, waits for already-delivered sample callbacks, then
    /// releases callbacks and hardware. Completion is always delivered on the
    /// main queue; safe to call repeatedly.
    func stop(completion: @escaping () -> Void = {}) {
        stateLock.lock()
        generation &+= 1
        let stoppedGeneration = generation
        stopping = true
        stateLock.unlock()
        lifecycleQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            self.stateLock.lock()
            let lastDevice = self.resolvedDevice
            self.stateLock.unlock()
            self.teardownSession()
            BluetoothInputKeeper.shared.endRecordingAndLinger(device: lastDevice)
            self.stateLock.lock()
            if self.generation == stoppedGeneration {
                self.selectedUID = nil
                self.resolvedDevice = nil
                self.followsSystemDefault = false
                self.chosenUID = nil
                self.recoversLostInput = { false }
                self.input.forgetSwap()
                self.onBuffer = nil
                self.onFailure = nil
            }
            self.stateLock.unlock()
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// lifecycleQueue only.
    private func teardownSession() {
        output?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
        sampleQueue.sync {}
        removeObservers()
        stateLock.lock()
        input.sessionTornDown()
        stateLock.unlock()
        session = nil
        output = nil
    }

    /// lifecycleQueue only. Holds the start until the resolved device stops
    /// moving, so a Bluetooth route switch cannot be bound mid-flight. A plan
    /// that does not wait returns `initial` without sleeping, so a stable wired
    /// microphone pays no latency. Returns nil when a newer start or a stop
    /// superseded this one.
    private func settleRoute(
        plan: MicrophoneRouteSettle.Plan,
        initial: (device: AVCaptureDevice, resolution: MicrophoneResolution),
        generation: UInt64,
        resolve: () -> (device: AVCaptureDevice, resolution: MicrophoneResolution)?
    ) -> (device: AVCaptureDevice, resolution: MicrophoneResolution)? {
        guard plan.waits else { return initial }
        var state = MicrophoneRouteSettleState(
            plan: plan, firstUID: initial.device.uniqueID,
            at: ProcessInfo.processInfo.systemUptime)
        var current = initial
        while true {
            guard generationMatches(generation) else { return nil }
            if case .bind(let uid) = state.observe(
                current.device.uniqueID, at: ProcessInfo.processInfo.systemUptime) {
                // Bind the device the state machine settled on, not the one seen
                // before its verdict.
                if uid != current.device.uniqueID, let next = resolve() {
                    current = next
                }
                return current
            }
            Thread.sleep(forTimeInterval: plan.pollInterval)
            if let next = resolve() { current = next }
        }
    }

    /// Replaces the running input without ending the take.
    ///
    /// Buffers keep flowing to the same `onBuffer` callback, so the caller's
    /// chunk stream and take identity are untouched: this is one take recorded
    /// from two devices, used when a lid-closed built-in microphone is
    /// delivering digital silence. The old session is detached first; two live
    /// taps would splice two devices into the same 100 ms chunk grid.
    func switchInput(
        to uid: String,
        completion: @escaping (Result<MicrophoneDevice, Error>) -> Void
    ) {
        stateLock.lock()
        let swapGeneration = generation
        let isLive = input.isLive(stopping: stopping)
        stateLock.unlock()
        guard isLive else {
            DispatchQueue.main.async { completion(.failure(CaptureError.noDevice)) }
            return
        }

        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            // A newer start, or a stop, may have replaced the session while
            // this swap sat in the queue. Check before touching anything:
            // detaching first would kill the new take's input, which is exactly
            // the take the user is now speaking into.
            guard self.swapIsCurrent(swapGeneration) else {
                DispatchQueue.main.async {
                    completion(.failure(CaptureError.sessionDidNotStart))
                }
                return
            }
            do {
                let devices = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.microphone], mediaType: .audio,
                    position: .unspecified).devices
                guard let device = devices.first(where: { $0.uniqueID == uid }) else {
                    throw CaptureError.noDevice
                }
                // A Bluetooth target needs the settle a start gets: opening it
                // is what moves the headset onto its two-way route, and binding
                // mid-switch records the wrong thing. Done before detaching, so
                // the take keeps its current audio while the route settles.
                if AudioTransport.isBluetooth(device.transportType) {
                    Thread.sleep(forTimeInterval: MicrophoneRouteSettle.stableWindow)
                    guard self.swapIsCurrent(swapGeneration) else {
                        DispatchQueue.main.async {
                            completion(.failure(CaptureError.sessionDidNotStart))
                        }
                        return
                    }
                }
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                let session = AVCaptureSession()
                session.beginConfiguration()
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    throw CaptureError.cannotAddInput
                }
                session.addInput(input)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    throw CaptureError.cannotAddOutput
                }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: self.sampleQueue)
                session.commitConfiguration()

                // The replacement is ready to run: detach the old session only
                // now, so the take keeps its audio through the whole build.
                self.output?.setSampleBufferDelegate(nil, queue: nil)
                self.session?.stopRunning()
                self.sampleQueue.sync {}
                self.removeObservers()

                self.stateLock.lock()
                guard MicrophoneSwapPolicy.maySwap(
                    requestedGeneration: swapGeneration,
                    currentGeneration: self.generation,
                    stopping: self.stopping) else {
                    self.stateLock.unlock()
                    output.setSampleBufferDelegate(nil, queue: nil)
                    DispatchQueue.main.async {
                        completion(.failure(CaptureError.sessionDidNotStart))
                    }
                    return
                }
                self.input.sessionInstalled()
                self.selectedUID = uid
                self.failureReported = false
                let resolved = Self.describe(device)
                self.resolvedDevice = resolved
                self.stateLock.unlock()
                self.session = session
                self.output = output
                self.installObservers(for: session)
                session.startRunning()
                guard session.isRunning else { throw CaptureError.sessionDidNotStart }
                DispatchQueue.main.async { completion(.success(resolved)) }
            } catch {
                // The old input is already detached, so say so: the take ends
                // visibly through the failure path instead of recording silence.
                self.reportFailure("Could not switch microphone: \(error.localizedDescription)")
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func generationIsCurrent(_ value: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation == value && !stopping
    }

    private func generationMatches(_ value: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation == value
    }

    /// Whether a queued input swap still owns the session it was requested for.
    private func swapIsCurrent(_ requestedGeneration: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return MicrophoneSwapPolicy.maySwap(
            requestedGeneration: requestedGeneration,
            currentGeneration: generation,
            stopping: stopping)
    }

    private func finishStartFailure(
        _ error: Error,
        generation failedGeneration: UInt64,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        stateLock.lock()
        let shouldReport = generation == failedGeneration
        if shouldReport {
            stopping = true
            selectedUID = nil
            recoversLostInput = { false }
            onBuffer = nil
            onFailure = nil
        }
        stateLock.unlock()
        guard shouldReport else { return }
        DispatchQueue.main.async { completion(.failure(error)) }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            reportFailure("Microphone delivered an unreadable audio format")
            return
        }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0,
              frames <= Int(Int32.max),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        // AVAudioPCMBuffer exposes zero-length AudioBuffers until frameLength
        // is set. CoreMedia requires a pre-populated list whose byte sizes can
        // hold the requested copy.
        buffer.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames),
            into: buffer.mutableAudioBufferList)
        guard status == noErr else {
            reportFailure("Microphone PCM copy failed (\(status))")
            return
        }
        stateLock.lock()
        let callback = stopping ? nil : onBuffer
        stateLock.unlock()
        callback?(buffer)
    }

    private func installObservers(for session: AVCaptureSession) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: session, queue: .main
        ) { [weak self] note in
            let detail = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?
                .localizedDescription ?? "unknown runtime error"
            self?.reportFailure("Microphone capture stopped: \(detail)")
        })
        observers.append(center.addObserver(
            forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main
        ) { [weak self] _ in
            self?.reportFailure("Microphone capture was interrupted")
        })
        observers.append(center.addObserver(
            forName: .veloraDefaultInputDeviceChanged, object: nil, queue: .main
        ) { [weak self] _ in
            self?.systemDefaultInputChanged()
        })
        observers.append(center.addObserver(
            forName: .veloraAudioInputDevicesChanged, object: nil, queue: .main
        ) { [weak self] _ in
            self?.deviceListChanged()
        })
    }

    /// Main queue only. The device list changed while a take is recording, or
    /// a swap just ended. When the device the take is on has gone and its
    /// owner allows it, the take moves to the next device on the ladder
    /// instead of ending: the words already spoken are the user's, and the
    /// rest of the sentence can still be recorded. Every other take reports
    /// the loss, and its owner decides what the captured audio is worth.
    private func deviceListChanged() {
        stateLock.lock()
        let selected = selectedUID
        let chosen = chosenUID
        let busy = input.swapInFlight
        let live = input.isLive(stopping: stopping)
        let recovers = recoversLostInput
        stateLock.unlock()
        guard live, let selected else { return }
        let devices = Self.connectedMicrophones()
        guard !devices.contains(where: { $0.uniqueID == selected }) else { return }

        switch LostInputRecovery.decide(
            lostUID: selected,
            ladder: Self.ladder(chosenUID: chosen, devices: devices),
            switchInFlight: busy,
            recoveryAllowed: recovers()) {
        case .waitForSwitch:
            veloraLog("Velora: microphone disconnected while a switch is running")
        case .endTake:
            reportFailure("The selected microphone disconnected")
        case .switchTo(let uid):
            let name = devices.first(where: { $0.uniqueID == uid })?.localizedName ?? uid
            veloraLog("Velora: microphone disconnected mid-take; continuing on \(name)")
            follow(to: uid, failure: "Could not switch to another microphone")
        }
    }

    /// Moves the running take to another device, one swap at a time. A swap
    /// that a stop or a newer take superseded is not this take's failure and
    /// must not end the take that replaced it. A swap that lands reads the
    /// device list once more, because the device it landed on may already be
    /// gone and no further notification is coming for it.
    private func follow(to uid: String, failure: String) {
        stateLock.lock()
        guard input.beginSwap() else {
            stateLock.unlock()
            return
        }
        let requestedGeneration = generation
        stateLock.unlock()
        switchInput(to: uid) { [weak self] result in
            guard let self else { return }
            var failureDetail: String?
            if case .failure(let error) = result {
                failureDetail = error.localizedDescription
            }
            self.stateLock.lock()
            let end = self.generation == requestedGeneration
                ? self.input.endSwap(succeeded: failureDetail == nil) : nil
            self.stateLock.unlock()
            switch end {
            case .recheckDevices:
                self.deviceListChanged()
            case .endTake:
                self.reportFailure("\(failure): \(failureDetail ?? "unknown error")")
            case nil:
                break
            }
        }
    }

    private func removeObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    /// The system default input moved while a take is recording. Follow it only
    /// when this take follows the system default; a device list that churns (a
    /// headset connecting, a dock appearing) must not start a swap that cannot
    /// work, so the decision is a pure rule.
    private func systemDefaultInputChanged() {
        stateLock.lock()
        let follows = followsSystemDefault
        let current = resolvedDevice?.uid
        let busy = input.swapInFlight
        let live = input.isLive(stopping: stopping)
        stateLock.unlock()
        guard live else { return }

        let newDefault = AudioInputDevices.systemDefaultUID()
        let connected = AudioInputDevices.current()
        let decision = DefaultInputHotSwap.decide(DefaultInputHotSwap.Evidence(
            followsSystemDefault: follows,
            currentUID: current,
            newDefaultUID: newDefault,
            isConnected: newDefault.map { uid in
                connected.contains { $0.uid == uid }
            } ?? false,
            isExcluded: newDefault.map {
                AppConfig.shared.excludedInputDeviceUIDs.contains($0)
            } ?? false,
            switchInFlight: busy))

        switch decision {
        case .keep(let reason):
            veloraLog("Velora: default input change ignored — \(reason)")
        case .switchTo(let uid):
            let name = connected.first(where: { $0.uid == uid })?.name ?? uid
            veloraLog("Velora: system default input moved to \(name); following it")
            follow(to: uid, failure: "Could not follow the new default microphone")
        }
    }

    private func reportFailure(_ message: String) {
        stateLock.lock()
        let shouldReport = !stopping && !failureReported
        if shouldReport { failureReported = true }
        let reportedGeneration = generation
        stateLock.unlock()
        guard shouldReport else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let callback = self.generation == reportedGeneration && !self.stopping
                ? self.onFailure : nil
            self.stateLock.unlock()
            callback?(message)
        }
    }
}
