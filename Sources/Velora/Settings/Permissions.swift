import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import IOKit.hid

/// What the Settings permissions card lists: the four grants a user can fix.
enum PermissionKind: String, CaseIterable, Identifiable {
    case microphone, accessibility, inputMonitoring, systemAudio
    var id: String { rawValue }
}

/// `onUse` is a grant macOS lets an app ask for only when it starts using it
/// and offers no public way to read first (System Audio Recording).
enum PermissionStatus: Equatable {
    case granted, needed, denied, onUse
}

/// TCC permission checks and System Settings deep links.
///
/// Velora needs three grants:
/// - **Microphone** — audio capture.
/// - **Input Monitoring** (`kIOHIDRequestTypeListenEvent`) — the keyboard
///   `CGEventTap`/`NSEvent` global monitor receives key events only with this
///   grant. Accessibility does **not** substitute for it on modern macOS:
///   without Input Monitoring the tap is created successfully but is silently
///   starved of events, so the hotkey looks dead in every mode while the
///   menubar (needing no permission) still works.
/// - **Accessibility** — filtering matched combo hotkeys, reading selections,
///   and posting the synthesized ⌘V that inserts text.
///
/// All are requested during onboarding, never at launch (design brief §4.2).
enum Permissions {
    // MARK: - Microphone

    static var microphoneGranted: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static var microphoneDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    /// Triggers the system microphone prompt (or no-ops if already resolved).
    static func requestMicrophone(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    // MARK: - Input Monitoring (keyboard event delivery)

    /// True when the process may listen to global key events. This is the
    /// grant the hotkey actually depends on.
    static var inputMonitoringGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    /// Triggers the system Input Monitoring prompt (adds Velora to the list
    /// and, on first ask, shows the grant dialog). Returns the immediate
    /// status; the user may still be mid-dialog, so callers should re-poll.
    @discardableResult
    static func requestInputMonitoring() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    static func openInputMonitoringSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    // MARK: - Accessibility

    static var accessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// Asks the system to show the Accessibility prompt for this process.
    static func promptAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// True when Screen Recording is granted for this process (enables on-device
    /// OCR for text inside images). Note: macOS may require relaunching the app
    /// after toggling the switch in System Settings before this returns true.
    static var screenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Optional local OCR permission, requested only by the Settings button.
    /// Denial does not enter anyMissing or prevent ordinary dictation.
    static func requestScreenText() {
        _ = CGRequestScreenCaptureAccess()
        openScreenRecordingSettings()
    }

    static func openScreenRecordingSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    static func openCalendarSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
    }

    // MARK: - System Settings deep links

    static func openAccessibilitySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    static func openMicrophoneSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    static func openAutomationSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    }

    // MARK: - Settings card

    /// One permission row's live state, in the order the Settings card lists
    /// them. Microphone and Input Monitoring tell "not asked yet" from
    /// "refused"; Accessibility does not, so it is only ever Granted or Needed.
    static func status(of kind: PermissionKind) -> PermissionStatus {
        switch kind {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .denied, .restricted: return .denied
            default: return .needed
            }
        case .accessibility:
            return accessibilityGranted ? .granted : .needed
        case .inputMonitoring:
            switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
            case kIOHIDAccessTypeGranted: return .granted
            case kIOHIDAccessTypeDenied: return .denied
            default: return .needed
            }
        case .systemAudio:
            return .onUse
        }
    }

    /// The Grant action: the system prompt for this permission.
    static func grant(_ kind: PermissionKind, completion: @escaping () -> Void) {
        switch kind {
        case .microphone: requestMicrophone { _ in completion() }
        case .accessibility: promptAccessibility(); completion()
        case .inputMonitoring: requestInputMonitoring(); completion()
        case .systemAudio: completion()  // asked when a meeting starts; see PermissionStatus.onUse
        }
    }

    static func openSettings(for kind: PermissionKind) {
        switch kind {
        case .microphone: openMicrophoneSettings()
        case .accessibility: openAccessibilitySettings()
        case .inputMonitoring: openInputMonitoringSettings()
        case .systemAudio: openScreenRecordingSettings()
        }
    }

    /// True for a bare `swift build` binary: macOS ties its grants to the
    /// app that launched it, not to Velora.
    static var isDevelopmentBuild: Bool { Bundle.main.bundleURL.pathExtension != "app" }

    private static func openSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    /// True when any required permission is missing (drives the degraded
    /// menubar state + "Check Permissions…" item).
    static var anyMissing: Bool {
        !microphoneGranted || !inputMonitoringGranted || !accessibilityGranted
    }
}
