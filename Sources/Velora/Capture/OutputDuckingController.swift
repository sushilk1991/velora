import CoreAudio
import AudioToolbox
import Foundation

/// Access is explicitly device-bound: a route change during recording must
/// never restore one device's volume onto another device.
protocol OutputVolumeControlling {
    func defaultDevice() -> AudioObjectID?
    func readVolume(device: AudioObjectID) -> Float?
    @discardableResult
    func writeVolume(_ scalar: Float, device: AudioObjectID) -> Bool
    func isMuted(device: AudioObjectID) -> Bool?
    @discardableResult
    func writeMuted(_ muted: Bool, device: AudioObjectID) -> Bool
}

extension OutputVolumeControlling {
    @discardableResult
    func writeMuted(_ muted: Bool, device: AudioObjectID) -> Bool { false }
}

struct SystemOutputVolume: OutputVolumeControlling {
    func defaultDevice() -> AudioObjectID? {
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

    private func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    func readVolume(device: AudioObjectID) -> Float? {
        var scalar = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = volumeAddress()
        guard AudioHardwareServiceGetPropertyData(
            device, &address, 0, nil, &size, &scalar) == noErr,
              scalar.isFinite, (0...1).contains(scalar)
        else { return nil }
        return scalar
    }

    func writeVolume(_ scalar: Float, device: AudioObjectID) -> Bool {
        guard scalar.isFinite else { return false }
        var address = volumeAddress()
        var settable = DarwinBoolean(false)
        guard AudioHardwareServiceIsPropertySettable(device, &address, &settable) == noErr,
              settable.boolValue else { return false }
        var value = Float32(max(0, min(1, scalar)))
        return AudioHardwareServiceSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    func isMuted(device: AudioObjectID) -> Bool? {
        var muted = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            device, &address, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    func writeMuted(_ muted: Bool, device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
              settable.boolValue else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

/// Device-bound output ducking and muting for foreground dictation only.
/// Muted/silent outputs and devices without a settable master volume/mute are
/// left alone. Restore targets the original device and respects any volume or
/// mute adjustment the user made while recording. Calls belong to the main queue.
final class OutputDuckingController {
    static let duckFraction: Float = 1.0 / 3.0
    /// Half of a 1/16 (0.0625) Bluetooth/macOS volume notch plus margin:
    /// absorbs hardware quantization on AirPods while still respecting a
    /// real manual volume key press (>= 0.0625).
    static let manualChangeTolerance: Float = 0.035

    private enum Lease {
        case volume(device: AudioObjectID, original: Float, ducked: Float)
        case muted(device: AudioObjectID)
    }

    private let volume: OutputVolumeControlling
    private var lease: Lease?
    var isDucked: Bool {
        if case .volume = lease { return true }
        return false
    }
    var isMutedByDictation: Bool {
        if case .muted = lease { return true }
        return false
    }

    init(volume: OutputVolumeControlling = SystemOutputVolume()) {
        self.volume = volume
    }

    func duckForDictation() {
        guard lease == nil, let device = volume.defaultDevice(),
              volume.isMuted(device: device) != true,
              let current = volume.readVolume(device: device),
              current.isFinite, current > 0, current <= 1 else { return }
        let ducked = current * Self.duckFraction
        guard volume.writeVolume(ducked, device: device) else { return }
        // Bluetooth headsets (e.g. AirPods) quantize VirtualMainVolume to 1/16
        // steps. Read back what the device actually settled to so restore knows
        // the true baseline instead of misreading quantization as a manual edit.
        let settled = volume.readVolume(device: device) ?? ducked
        lease = .volume(device: device, original: current, ducked: settled)
    }

    func muteForDictation() {
        guard lease == nil, let device = volume.defaultDevice(),
              volume.isMuted(device: device) != true else { return }
        guard volume.writeMuted(true, device: device) else { return }
        lease = .muted(device: device)
    }

    func restoreAfterDictation() { restore() }
    func restoreImmediatelyForTermination() { restore() }

    private func restore() {
        guard let previous = lease else { return }
        lease = nil
        switch previous {
        case .volume(let device, let original, let ducked):
            // Do not undo a manual volume change, or act on a vanished device.
            guard let current = volume.readVolume(device: device),
                  abs(current - ducked) < Self.manualChangeTolerance else { return }
            volume.writeVolume(original, device: device)
        case .muted(let device):
            // Only unmute if still muted (respect a manual unmute mid-take).
            guard volume.isMuted(device: device) == true else { return }
            volume.writeMuted(false, device: device)
        }
    }
}
