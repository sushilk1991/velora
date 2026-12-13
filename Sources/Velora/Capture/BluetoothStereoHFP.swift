import AppKit
import CoreAudio
import Foundation

/// Pure badge label helper for the HUD when recording on AirPods or another
/// Bluetooth headset with Stereo HFP wideband active.
enum BluetoothBadgeLabel {
    static func label(for device: MicrophoneDevice?, stereoHFPActive: Bool) -> String? {
        guard let device, device.isBluetooth else { return nil }
        let lower = device.name.lowercased()
        if lower.contains("airpods") {
            return stereoHFPActive ? "AirPods HD" : "AirPods"
        }
        return stereoHFPActive ? "BT HD" : nil
    }
}

/// Pure volume-ramp helper for clickless A2DP ↔ Stereo HFP transitions.
enum StereoHFPVolumeRamp {
    static func steps(from start: Float, to end: Float, count: Int) -> [Float] {
        let clampedCount = max(1, count)
        let s = max(0, min(1, start))
        let e = max(0, min(1, end))
        return (1...clampedCount).map { idx in
            let t = Float(idx) / Float(clampedCount)
            // Ease-out curve avoids abrupt perceived loudness jumps.
            let eased = 1 - pow(1 - t, 2)
            return s + (e - s) * eased
        }
    }
}

/// Manages macOS CoreAudio Stereo HFP (`'btfo'` /
/// `kBluetoothAudioDevicePropertyFormat`) and clickless volume crossfading on
/// AirPods / Bluetooth headsets so wideband microphone capture starts cleanly
/// without trashing stereo playback or popping volume levels.
final class BluetoothStereoHFPController {
    static let shared = BluetoothStereoHFPController()

    /// CoreAudio 4-char property selector `'btfo'` (`0x6274666f`) used by macOS
    /// Bluetooth Audio HAL to toggle Stereo HFP (wideband mic + stereo output).
    static let stereoHFPSelector: AudioObjectPropertySelector = 0x6274_666f

    private let volume: OutputVolumeControlling
    private let workQueue = DispatchQueue(
        label: "com.velora.capture.stereohfp", qos: .userInitiated)
    private let lock = NSLock()
    private var activeOutputID: AudioDeviceID?
    private var savedVolume: Float?
    private var engaged = false
    private var awaitingLiveInput = false
    private var fallbackRestoreItem: DispatchWorkItem?
    private var generation: UInt64 = 0

    var isStereoHFPActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return engaged
    }

    init(volume: OutputVolumeControlling = SystemOutputVolume()) {
        self.volume = volume
    }

    /// Best-effort engages Stereo HFP on the paired Bluetooth output device
    /// before capturing from a Bluetooth microphone. Safe no-op on wired/built-in
    /// microphones or macOS builds where the device does not expose `'btfo'`.
    func prepareForBluetoothInput(deviceUID: String, deviceName: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            guard let outputID = self.bluetoothOutputDeviceID(matchingName: deviceName),
                  self.supportsStereoHFP(device: outputID) else {
                self.lock.lock()
                self.engaged = false
                self.lock.unlock()
                return
            }

            self.lock.lock()
            self.generation &+= 1
            let gen = self.generation
            let alreadyEngaged = self.engaged && self.activeOutputID == outputID
            self.fallbackRestoreItem?.cancel()
            self.fallbackRestoreItem = nil
            self.lock.unlock()

            if alreadyEngaged {
                // Already warm on this headset: zero transition cost.
                return
            }

            let initialVolume = self.volume.readVolume(device: outputID)
            let muted = self.volume.isMuted(device: outputID) ?? false
            if let initialVolume, !muted, initialVolume > 0.02 {
                self.rampVolume(device: outputID, from: initialVolume, to: 0, steps: 5, stepDelayMs: 10)
            }

            let setOK = self.writeStereoHFP(device: outputID, enabled: true)
            self.lock.lock()
            guard self.generation == gen else {
                self.lock.unlock()
                return
            }
            if setOK {
                self.activeOutputID = outputID
                self.savedVolume = muted ? nil : initialVolume
                self.engaged = true
                self.awaitingLiveInput = true
                veloraLog("Velora: Stereo HFP enabled (btfo=1) for \(deviceName)")
            } else {
                self.engaged = false
            }
            self.lock.unlock()

            guard setOK else {
                if let initialVolume, !muted {
                    self.volume.writeVolume(initialVolume, device: outputID)
                }
                return
            }

            // Fallback swell in case live PCM notification arrives late.
            let fallback = DispatchWorkItem { [weak self] in
                self?.swellAfterLiveInput(expectedGeneration: gen)
            }
            self.lock.lock()
            if self.generation == gen { self.fallbackRestoreItem = fallback }
            self.lock.unlock()
            self.workQueue.asyncAfter(deadline: .now() + 0.28, execute: fallback)
        }
    }

    /// Called once the first real non-silent PCM buffer arrives from the
    /// microphone so output volume smoothly swells back in right on cue.
    func notifyLiveInputArrived() {
        lock.lock()
        guard engaged, awaitingLiveInput else {
            lock.unlock()
            return
        }
        let gen = generation
        fallbackRestoreItem?.cancel()
        fallbackRestoreItem = nil
        lock.unlock()
        workQueue.async { [weak self] in
            self?.swellAfterLiveInput(expectedGeneration: gen)
        }
    }

    /// Releases Stereo HFP (`btfo=0`) and cleanly restores A2DP output volume
    /// when the warm linger expires, AirPods disconnect, or the app quits.
    func releaseStereoHFP() {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.generation &+= 1
            self.fallbackRestoreItem?.cancel()
            self.fallbackRestoreItem = nil
            let outputID = self.activeOutputID
            let saved = self.savedVolume
            let wasEngaged = self.engaged
            self.activeOutputID = nil
            self.savedVolume = nil
            self.engaged = false
            self.awaitingLiveInput = false
            self.lock.unlock()

            guard wasEngaged, let outputID else { return }
            let current = self.volume.readVolume(device: outputID)
            if let current, current > 0.02 {
                self.rampVolume(device: outputID, from: current, to: 0, steps: 4, stepDelayMs: 10)
            }
            _ = self.writeStereoHFP(device: outputID, enabled: false)
            if let restoreLevel = current ?? saved, restoreLevel > 0.01 {
                Thread.sleep(forTimeInterval: 0.04)
                self.rampVolume(device: outputID, from: 0, to: restoreLevel, steps: 5, stepDelayMs: 12)
            }
            veloraLog("Velora: Stereo HFP released (btfo=0)")
        }
    }

    private func swellAfterLiveInput(expectedGeneration: UInt64) {
        lock.lock()
        guard generation == expectedGeneration, engaged, awaitingLiveInput,
              let outputID = activeOutputID else {
            lock.unlock()
            return
        }
        awaitingLiveInput = false
        let target = savedVolume
        lock.unlock()

        if let target, target > 0.02 {
            rampVolume(device: outputID, from: 0, to: target, steps: 5, stepDelayMs: 12)
        }
    }

    private func rampVolume(
        device: AudioDeviceID, from start: Float, to end: Float, steps: Int, stepDelayMs: Int
    ) {
        let levels = StereoHFPVolumeRamp.steps(from: start, to: end, count: steps)
        for level in levels {
            _ = volume.writeVolume(level, device: device)
            Thread.sleep(forTimeInterval: Double(stepDelayMs) / 1000.0)
        }
    }

    private func bluetoothOutputDeviceID(matchingName name: String) -> AudioDeviceID? {
        if let defaultOut = volume.defaultDevice(),
           AudioTransport.isBluetooth(AudioInputDevices.transport(of: defaultOut)) {
            return defaultOut
        }
        // Fallback: scan all output devices for a matching Bluetooth device.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
            size > 0 else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return nil }
        return ids.first { id in
            guard AudioTransport.isBluetooth(AudioInputDevices.transport(of: id)),
                  hasOutputStreams(id) else { return false }
            let devName = deviceNameString(id) ?? ""
            return devName == name || devName.localizedCaseInsensitiveContains("airpods")
        }
    }

    private func supportsStereoHFP(device: AudioDeviceID) -> Bool {
        for scope in [kAudioObjectPropertyScopeGlobal, kAudioDevicePropertyScopeOutput] {
            var address = AudioObjectPropertyAddress(
                mSelector: Self.stereoHFPSelector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectHasProperty(device, &address) {
                var settable = DarwinBoolean(false)
                var size: UInt32 = 0
                if AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
                   settable.boolValue,
                   AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
                   size == UInt32(MemoryLayout<UInt32>.size) {
                    return true
                }
            }
        }
        return false
    }

    private func writeStereoHFP(device: AudioDeviceID, enabled: Bool) -> Bool {
        var value: UInt32 = enabled ? 1 : 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        for scope in [kAudioObjectPropertyScopeGlobal, kAudioDevicePropertyScopeOutput] {
            var address = AudioObjectPropertyAddress(
                mSelector: Self.stereoHFPSelector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(device, &address) else { continue }
            var settable = DarwinBoolean(false)
            var size: UInt32 = 0
            guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
                  settable.boolValue,
                  AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
                  size == expectedSize else { continue }
            if AudioObjectSetPropertyData(device, &address, 0, nil, expectedSize, &value) == noErr {
                return true
            }
        }
        return false
    }

    private func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private func deviceNameString(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cfName) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let cfName else { return nil }
        return cfName as String
    }
}

/// Keeps a Bluetooth/AirPods input device warm for a short linger window after
/// dictation finishes so back-to-back dictations skip the 500–1500ms Bluetooth
/// SCO negotiation and never clip the user's first word.
///
/// Automatically releases on linger expiry, system sleep, screen lock, device
/// disconnect, or app termination.
final class BluetoothInputKeeper {
    static let shared = BluetoothInputKeeper()

    /// Seconds to hold AirPods/Bluetooth input warm after a dictation ends.
    static let defaultLingerSeconds: TimeInterval = 20

    private let queue = DispatchQueue(label: "com.velora.capture.inputkeeper", qos: .utility)
    private let lock = NSLock()
    private var heldDeviceID: AudioDeviceID?
    private var heldUID: String?
    private var ioProcID: AudioDeviceIOProcID?
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private var lingerWorkItem: DispatchWorkItem?
    private var recordingActive = false
    private var observersInstalled = false
    private var observers: [NSObjectProtocol] = []

    /// True when `uid` is currently held warm by CoreAudio so capture can skip
    /// the Bluetooth route-settle sleep.
    func isHoldingWarm(uid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return heldUID == uid && ioProcID != nil
    }

    /// Marks recording as active (cancelling any pending linger release).
    func beginRecording(device: MicrophoneDevice) {
        installLifecycleObserversOnce()
        lock.lock()
        recordingActive = true
        lingerWorkItem?.cancel()
        lingerWorkItem = nil
        lock.unlock()
        if device.isBluetooth {
            BluetoothStereoHFPController.shared.prepareForBluetoothInput(
                deviceUID: device.uid, deviceName: device.name)
        }
    }

    /// Starts a lightweight warm CoreAudio hold for `defaultLingerSeconds` when
    /// a Bluetooth dictation stops, keeping AirPods ready for the next hotkey.
    func endRecordingAndLinger(device: MicrophoneDevice?, lingerSeconds: TimeInterval = defaultLingerSeconds) {
        lock.lock()
        recordingActive = false
        lingerWorkItem?.cancel()
        lingerWorkItem = nil
        lock.unlock()

        guard let device, device.isBluetooth else {
            releaseAll()
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.startHoldIfNeeded(uid: device.uid, name: device.name)
            let work = DispatchWorkItem { [weak self] in
                self?.releaseHoldIfIdle()
            }
            self.lock.lock()
            guard !self.recordingActive else {
                self.lock.unlock()
                return
            }
            self.lingerWorkItem = work
            self.lock.unlock()
            self.queue.asyncAfter(deadline: .now() + lingerSeconds, execute: work)
        }
    }

    /// Immediately releases any warm CoreAudio hold and Stereo HFP state.
    func releaseAll() {
        lock.lock()
        recordingActive = false
        lingerWorkItem?.cancel()
        lingerWorkItem = nil
        lock.unlock()
        queue.async { [weak self] in
            self?.teardownHoldLockedOnQueue()
            BluetoothStereoHFPController.shared.releaseStereoHFP()
        }
    }

    private func releaseHoldIfIdle() {
        lock.lock()
        let busy = recordingActive
        lingerWorkItem = nil
        lock.unlock()
        guard !busy else { return }
        teardownHoldLockedOnQueue()
        BluetoothStereoHFPController.shared.releaseStereoHFP()
    }

    private func startHoldIfNeeded(uid: String, name: String) {
        lock.lock()
        let alreadyHolding = heldUID == uid && ioProcID != nil
        lock.unlock()
        if alreadyHolding { return }

        teardownHoldLockedOnQueue()
        guard let device = AudioInputDevices.current().first(where: { $0.uid == uid }) else {
            return
        }

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device.id, nil) { _, _, _, _, _ in
            // Intentional no-op: keeps the Bluetooth input stream warm across
            // the linger window without allocating or touching audio memory.
        }
        guard status == noErr, let procID else { return }
        guard AudioDeviceStart(device.id, procID) == noErr else {
            AudioDeviceDestroyIOProcID(device.id, procID)
            return
        }

        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.releaseAll()
        }
        _ = AudioObjectAddPropertyListenerBlock(device.id, &aliveAddress, queue, listener)

        lock.lock()
        heldDeviceID = device.id
        heldUID = uid
        ioProcID = procID
        aliveListener = listener
        lock.unlock()
        veloraLog("Velora: holding Bluetooth input warm for \(name)")
    }

    private func teardownHoldLockedOnQueue() {
        lock.lock()
        let devID = heldDeviceID
        let procID = ioProcID
        let listener = aliveListener
        heldDeviceID = nil
        heldUID = nil
        ioProcID = nil
        aliveListener = nil
        lock.unlock()

        guard let devID else { return }
        if let listener {
            var aliveAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectRemovePropertyListenerBlock(devID, &aliveAddress, queue, listener)
        }
        if let procID {
            _ = AudioDeviceStop(devID, procID)
            _ = AudioDeviceDestroyIOProcID(devID, procID)
        }
    }

    private func installLifecycleObserversOnce() {
        lock.lock()
        guard !observersInstalled else {
            lock.unlock()
            return
        }
        observersInstalled = true
        lock.unlock()

        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.releaseAll()
        }
        let lockObs = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { [weak self] _ in
            self?.releaseAll()
        }
        lock.lock()
        observers = [sleepObs, lockObs]
        lock.unlock()
    }
}
