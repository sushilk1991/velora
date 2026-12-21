// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation

/// The two microphone surfaces a user meets before they dictate: the pill's
/// Microphone submenu (V-21) and the onboarding check card's diagnostics
/// (V-30). Pure shapes: no microphone is opened and no grant is required.
enum MicSurfaceSelftest {
    static func run() {
        testMicrophoneMenuShape()
        testExclusionRules()
        testExclusionRoundTripsThroughSettings()
        testDiagnosticLine()
        testLevelMath()
        testCapsuleOptionMenu()
    }

    private static func expect(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) {
        Selftest.expect(condition, message, file: file, line: line)
    }

    private static let builtIn = AudioInputDevices.Device(uid: "builtin", name: "MacBook Pro Microphone", id: 1, isBuiltIn: true)
    private static let airpods = AudioInputDevices.Device(uid: "airpods", name: "AirPods Pro", id: 2, isBuiltIn: false)
    private static let studio = AudioInputDevices.Device(uid: "usb", name: "Studio Mic", id: 3, isBuiltIn: false)

    private static func plan(
        _ devices: [AudioInputDevices.Device], chosen: String? = nil, excluded: [String] = [],
        resolved: String = "builtin"
    ) -> HUDMicrophoneMenuBuilder.Plan {
        HUDMicrophoneMenuBuilder.plan(devices: devices, chosenUID: chosen, excludedUIDs: excluded, resolvedUID: resolved)
    }

    // MARK: - V-21: the Microphone submenu

    private static func testMicrophoneMenuShape() {
        let defaultPlan = plan([builtIn, airpods])
        expect(defaultPlan.rows.first?.kind == .systemDefault && defaultPlan.rows.first?.state == true,
               "System Default leads the submenu and is checked when nothing is chosen")
        expect(defaultPlan.rows.contains { $0.kind == .device(uid: "builtin") }, "every connected microphone has a row")
        expect(defaultPlan.rows.last?.kind == .exclude(uid: "builtin"),
               "the exclude action names the resolved microphone (got \(defaultPlan.rows.last?.title ?? "none"))")
        expect(defaultPlan.excludedRows.isEmpty, "nothing is excluded, so there is no excluded group")

        let chosenPlan = plan([builtIn, airpods], chosen: "airpods", resolved: "airpods")
        expect(chosenPlan.rows.contains { $0.kind == .device(uid: "airpods") && $0.state },
               "the chosen microphone carries the checkmark")
        expect(chosenPlan.rows.last?.kind == .exclude(uid: "airpods"), "the exclude action follows an explicit pick")

        expect(!plan([builtIn]).rows.contains { if case .exclude = $0.kind { return true } else { return false } },
               "the only connected microphone offers no exclude action")

        let excludedPlan = plan([builtIn, studio], excluded: ["usb"])
        expect(excludedPlan.excludedRows.count == 1 && excludedPlan.excludedRows.first?.kind == .reenable(uid: "usb"),
               "an excluded, connected microphone is listed for one-click re-enabling")
        expect(excludedPlan.rows.contains { $0.kind == .excludedGroup },
               "the excluded group appears only when something is excluded")
        expect(!excludedPlan.rows.contains { $0.kind == .device(uid: "usb") }
                   || excludedPlan.rows.contains { $0.kind == .reenable(uid: "usb") },
               "the excluded microphone stays reachable through the group")
        expect(plan([builtIn, airpods], excluded: ["usb"]).excludedRows.first?.kind == .reenable(uid: "usb"),
               "an excluded microphone that is unplugged is still listed so it can be allowed again")
        expect(plan([builtIn], chosen: "usb").rows.contains { $0.kind == .missingChosen(uid: "usb") && !$0.enabled },
               "a chosen microphone that is unplugged keeps a disabled row")
    }

    private static func testExclusionRules() {
        typealias Exclusion = HUDMicrophoneExclusion
        let chosen = Exclusion.State(chosenUID: "usb", excludedUIDs: [])
        let excluded = Exclusion.excluding("usb", from: chosen)
        expect(excluded.excludedUIDs == ["usb"], "excluding a microphone adds it to the excluded list")
        expect(excluded.chosenUID == nil, "excluding the chosen microphone clears the choice instead of pinning it")
        let other = Exclusion.excluding("usb", from: .init(chosenUID: "builtin", excludedUIDs: []))
        expect(other.chosenUID == "builtin", "excluding another microphone leaves the chosen one alone")
        expect(other.excludedUIDs == ["usb"], "excluding another microphone still records the exclusion")
        expect(Exclusion.excluding("usb", from: .init(chosenUID: nil, excludedUIDs: ["usb"])).excludedUIDs == ["usb"],
               "excluding a microphone twice records it once")
        expect(Exclusion.excluding("  ", from: chosen) == chosen, "a blank uid changes nothing")
        let allowed = Exclusion.reenabling("usb", from: .init(chosenUID: nil, excludedUIDs: ["usb", "airpods"]))
        expect(allowed.excludedUIDs == ["airpods"], "allowing a microphone removes only that microphone")
        expect(allowed.chosenUID == nil, "allowing does not silently re-select the device")
    }

    /// The rule, applied the way the pill applies it. `--selftest` runs in a
    /// scratch home; the previous values are restored anyway.
    private static func testExclusionRoundTripsThroughSettings() {
        let config = AppConfig.shared
        let chosenBefore = config.inputDeviceUID
        let excludedBefore = config.excludedInputDeviceUIDs
        defer {
            config.inputDeviceUID = chosenBefore
            config.excludedInputDeviceUIDs = excludedBefore
        }
        config.inputDeviceUID = "usb"
        config.excludedInputDeviceUIDs = []
        let next = HUDMicrophoneExclusion.excluding(
            "usb", from: .init(chosenUID: config.inputDeviceUID, excludedUIDs: config.excludedInputDeviceUIDs))
        config.excludedInputDeviceUIDs = next.excludedUIDs
        if config.inputDeviceUID != next.chosenUID {
            config.inputDeviceUID = next.chosenUID
        }
        expect(config.excludedInputDeviceUIDs == ["usb"], "settings carry the exclusion after the pill action")
        expect(config.inputDeviceUID == nil, "settings fall back to System Default when the pick was excluded")
        let restored = HUDMicrophoneExclusion.reenabling(
            "usb", from: .init(chosenUID: config.inputDeviceUID, excludedUIDs: config.excludedInputDeviceUIDs))
        config.excludedInputDeviceUIDs = restored.excludedUIDs
        expect(config.excludedInputDeviceUIDs.isEmpty, "allowing the microphone clears it from settings again")
    }

    // MARK: - V-30: the onboarding diagnostic

    private static func testDiagnosticLine() {
        func kind(_ input: OnboardingMicDiagnostic.Input) -> OnboardingMicDiagnostic.Kind {
            OnboardingMicDiagnostic.line(input).kind
        }
        expect(kind(.init(accessGranted: false, accessDenied: true, devices: [builtIn], language: .english)) == .noAccess,
               "a denied microphone is not ready")
        expect(kind(.init(accessGranted: false, accessDenied: false, devices: [builtIn], language: .english)) == .noAccess,
               "an ungranted microphone is not ready")
        expect(kind(.init(accessGranted: true, devices: [], language: .english)) == .noDevices,
               "a granted microphone still requires a device")
        for (chosen, excluded) in [("airpods", [String]()), ("usb", []), ("airpods", ["airpods"])] {
            expect(kind(.init(accessGranted: true, devices: [builtIn, airpods], chosenUID: chosen,
                              systemDefaultUID: "builtin", excludedUIDs: excluded, language: .english)) == .ready,
                   "a chosen, missing or excluded microphone resolves through the device ladder (\(chosen), \(excluded))")
        }
    }

    private static func testLevelMath() {
        expect(OnboardingMicLevel.target(rms: 0) == 0, "silence is an empty bar")
        expect(OnboardingMicLevel.target(rms: 0.000_01) == 0, "below the floor the bar stays empty")
        // 0.5 RMS sits a hair under the -6 dBFS ceiling: nearly full, not 1.
        expect(OnboardingMicLevel.target(rms: 0.5) >= 0.95, "a loud signal nearly fills the bar")
        expect(OnboardingMicLevel.target(rms: 1) == 1, "the bar never exceeds full")
        let quiet = OnboardingMicLevel.target(rms: 0.001)
        let speech = OnboardingMicLevel.target(rms: 0.05)
        expect(quiet > 0 && quiet < speech && speech < 1,
               "speech sits between the floor and clipping (got \(quiet), \(speech))")
        let rise = OnboardingMicLevel.smoothed(previous: 0, target: 1)
        let fall = 1 - OnboardingMicLevel.smoothed(previous: 1, target: 0)
        expect(rise >= 0.5, "the bar rises in one or two steps (got \(rise))")
        expect(fall < rise / 2, "the bar falls more slowly than it rises")
        expect(fall < 0.2, "the bar falls slowly, so a pause does not read as broken")
        expect(OnboardingMicLevel.smoothed(previous: 0.4, target: 0.4) == 0.4, "a steady level does not drift")
    }

    // MARK: - The capsule option menu

    private static func testCapsuleOptionMenu() {
        var pickedValue: String?
        let trigger = CapsuleMenuTriggerNSView<String>()
        trigger.frame = NSRect(x: 0, y: 0, width: 120, height: 28)
        trigger.menuLabel = "Interface language"
        trigger.valueTitle = "English"
        trigger.selectedValue = "en"
        trigger.items = [
            CapsuleMenuItem("en", title: "English"),
            CapsuleMenuItem("es", title: "Español"),
            CapsuleMenuItem("fr", title: "Français", separatorBefore: true),
        ]
        trigger.onSelect = { pickedValue = $0 }
        expect(trigger.isFlipped, "capsule menu trigger uses flipped coordinates so menus pop below it")
        expect(trigger.acceptsFirstMouse(for: nil), "capsule menu opens on first click even when inactive")
        expect(trigger.hitTest(NSPoint(x: 10, y: 10)) === trigger, "enabled capsule trigger accepts clicks")
        trigger.isMenuEnabled = false
        expect(trigger.hitTest(NSPoint(x: 10, y: 10)) == nil, "disabled capsule trigger ignores clicks")
        trigger.isMenuEnabled = true

        let menu = trigger.buildMenu()
        expect(menu.items.count == 4, "menu contains 3 options + 1 separator (got \(menu.items.count))")
        expect(menu.items[0].state == .on, "selected item carries checkmark state")
        expect(menu.items[1].state == .off, "unselected item is unchecked")
        expect(menu.items[2].isSeparatorItem, "separatorBefore inserts an NSMenuItem separator")
        if let action = menu.items[1].action {
            _ = (menu.items[1].target as AnyObject?)?.perform(action, with: menu.items[1])
        }
        expect(pickedValue == "es", "picking a menu item invokes onSelect with its value")
    }
}
#endif
