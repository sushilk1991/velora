// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import SwiftUI

/// Dev-only real-window captures: `Velora --window-snapshot <dir>` orders in
/// the production shell windows, onboarding and the HUD pill, takes each
/// one's window-server image, and orders it out again. It shows what
/// `--snapshot`'s offscreen `cacheDisplay` cannot draw: window corners,
/// toolbar safe areas, glass and vibrancy.
///
///     --window-snapshot dir [--onscreen]
///       └ re-exec in place with CFFIXED_USER_HOME=<scratch>   ~/.velora → fixtures
///                           and VELORA_SCRATCH_DEFAULTS       defaults → <scratch>/defaults
///           └ HeadlessWindows.install()      every window parks off all displays
///               └ per shot: order in (parked) → settle → window-server image → orderOut
///
/// Nothing shows on any display: each window is composited where no screen
/// is (`HeadlessWindows`), so whoever is using the Mac sees and loses
/// nothing. The app is never activated (grey traffic lights, no Dock icon,
/// no menu bar), and no engine, hotkey, or status item is started. No
/// Screen Recording grant is needed. `--onscreen` (or
/// `VELORA_ONSCREEN_SNAPSHOT=1`) shows the windows over the desktop
/// instead, for a look at glass over real content; ask the owner first.
/// The binary embeds the app's Info.plist, so
/// `.standard` would be the installed app's defaults domain: the re-exec'd
/// process swaps AppConfig onto an absolute-path suite inside the scratch
/// home. Debug builds only, and after the exec the process refuses any home
/// but a fresh one it made itself before the exec (`isHarnessHome`), so
/// caller-set variables cannot point the fixtures at the live stores.
///
/// The scratch-home gate (`enterScratchHome` and its helpers) compiles in
/// every build but the DMG: `--selftest` runs behind it in debug and release.
enum WindowSnapshot {
    private static let homeKey = "VELORA_WINDOW_SNAPSHOT_HOME"
    private static let homePrefix = "velora-window-snapshot-"
    /// Written into the scratch home before the exec: the pid, which execv
    /// keeps.
    private static let markerName = ".velora-window-snapshot"
    /// This run's scratch home once it checks out; removed at exit.
    private static var scratchHome: URL?
    private static var scratchParent: URL?
    #if DEBUG
    /// Enough for SwiftUI to swap panes and run their async loads.
    private static let settle: Duration = .milliseconds(900)
    private static let mainSizes = [
        NSSize(width: 980, height: 640),
        NSSize(width: 1180, height: 760),
        NSSize(width: 1600, height: 1000),
    ]
    /// MainWindowController's minimum; the last main shot asks for less.
    private static let mainMinimum = NSSize(width: 960, height: 620)
    private static let belowMinimum = NSSize(width: 500, height: 400)
    private static let settingsSize = NSSize(width: 780, height: 640)

    /// Shots taken, and how many fell back to `cacheDisplay`.
    private static var shots = 0
    private static var fallbacks = 0

    static func run(outputDir: String, onScreen: Bool) -> Never {
        enterScratchHome(label: "window-snapshot")

        let app = NSApplication.shared
        if onScreen {
            app.setActivationPolicy(.accessory)
        } else {
            HeadlessWindows.install()
        }
        let dir = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task { @MainActor in
            await shootAll(into: dir)
            HeadlessWindows.sweep()
            let escapes = HeadlessWindows.escapes
            print("window-snapshot: \(shots) shots, \(fallbacks) drawn offscreen, "
                + (onScreen ? "shown on screen (--onscreen)" : "\(escapes.count) windows over a display"))
            escapes.forEach { print("window-snapshot: over a display: \($0)") }
            exit(escapes.isEmpty ? 0 : 1)
        }
        app.run()
        exit(1)  // app.run never returns
    }
    #endif

    // Shared gate: internal so both dev harnesses run behind it,
    // `--window-snapshot` (`run` above) and `--snapshot`
    // (`SnapshotRenderer.run`), and `--selftest` (main.swift).
    /// Puts this command in a scratch home before anything touches
    /// ~/.velora or the defaults. The process re-execs itself in place there
    /// with the same arguments; execv keeps the pid, process group and
    /// signal routing, so killing the launched pid stops the run and its exit
    /// status is the command's own. After the exec it returns once its home
    /// and defaults suite check out, and exits 2 otherwise. `label` starts
    /// each message ("window-snapshot: …").
    ///
    ///     launch (no homeKey) ── make + mark home ── setenv ── execv ─┐
    ///     same pid (homeKey set) ◀────────────────────────────────────┘
    ///       └ validate ── atexit(remove home) ── return to the command
    static func enterScratchHome(label: String, temporaryDirectory: URL? = nil) {
        let parent = temporaryDirectory ?? FileManager.default.temporaryDirectory
        guard let home = ProcessInfo.processInfo.environment[homeKey] else {
            exit(relaunchInScratchHome(label: label, temporaryDirectory: parent))
        }

        // CFFIXED_USER_HOME must have redirected ~ to a fresh home this
        // process made before its exec, and the defaults suite must live
        // inside it, before anything touches ~/.velora; otherwise stop rather
        // than seed the live stores.
        let homeURL = URL(fileURLWithPath: home)
        let resolvedHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let expectedDefaults = homeURL.appendingPathComponent("defaults").path
        guard isHarnessHome(
                homeURL, realHome: realHome,
                temporaryDirectory: parent,
                ownerPID: getpid()),
              resolvedHome.path == homeURL.resolvingSymlinksInPath().path,
              ProcessInfo.processInfo.environment[AppConfig.scratchDefaultsKey] == expectedDefaults else {
            print("\(label): home is \(resolvedHome.path), not a scratch home this harness made; refusing")
            exit(2)
        }

        // Nothing outlives the process to clean up after it, so the run
        // removes its own home on any `exit`, failing tests included. A
        // signal or crash leaves it in $TMPDIR.
        scratchHome = homeURL
        scratchParent = parent
        atexit {
            WindowSnapshot.removeScratchHome()
        }
    }

    /// Re-execs this binary in place with ~ pointed at a fresh scratch
    /// directory. Returns only when that fails, after removing the directory:
    /// 2 when a variable cannot be set (without `homeKey` the new image
    /// would re-exec again, leaking a home per pass), 1 otherwise.
    private static func relaunchInScratchHome(label: String, temporaryDirectory: URL) -> Int32 {
        let home = temporaryDirectory
            .appendingPathComponent("\(homePrefix)\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            try makeScratchHome(at: home)
            seedModes(intoHome: home)
            guard let executable = Bundle.main.executablePath else {
                throw CocoaError(.executableNotLoadable)
            }

            let variables = [
                ("CFFIXED_USER_HOME", home.path),
                (homeKey, home.path),
                (AppConfig.scratchDefaultsKey, home.appendingPathComponent("defaults").path),
            ]
            for (name, value) in variables {
                guard setenv(name, value, 1) == 0 else {
                    print("\(label): could not set \(name): \(String(cString: strerror(errno))); refusing")
                    return 2
                }
            }

            execv(executable, CommandLine.unsafeArgv)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOEXEC)
        } catch {
            print("\(label): \(error)")
            return 1
        }
    }

    /// Removes this run's scratch home at exit, after checking again that
    /// this process made it: cleanup must never delete anything else.
    private static func removeScratchHome() {
        guard let home = scratchHome, let parent = scratchParent,
              ownsHome(
                home, realHome: realHome,
                temporaryDirectory: parent,
                ownerPID: getpid()) else {
            return
        }

        try? FileManager.default.removeItem(at: home)
    }

    /// Creates an empty scratch home and marks it with this process's pid,
    /// which the process checks against its own after the exec.
    static func makeScratchHome(at home: URL) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try String(getpid()).write(
            to: home.appendingPathComponent(markerName), atomically: true, encoding: .utf8)
    }

    /// Whether `home` is a scratch home made for this run before its exec:
    /// one `ownsHome` accepts, and fresh, with nothing under `.velora` but
    /// the seeded modes.
    ///
    ///     $TMPDIR/velora-window-snapshot-<uuid>/
    ///       .velora-window-snapshot   "<owner pid>"
    ///       .velora/modes/            seeded built-ins only
    static func isHarnessHome(
        _ home: URL, realHome: URL, temporaryDirectory: URL, ownerPID: pid_t
    ) -> Bool {
        guard ownsHome(
                home, realHome: realHome, temporaryDirectory: temporaryDirectory,
                ownerPID: ownerPID) else {
            return false
        }

        let velora = (try? FileManager.default.contentsOfDirectory(
            atPath: home.standardizedFileURL.resolvingSymlinksInPath()
                .appendingPathComponent(".velora").path)) ?? []
        return velora.allSatisfy { $0 == "modes" }
    }

    /// Whether `ownerPID` marked `home` as its scratch home: a
    /// `velora-window-snapshot-*` directory directly inside the temporary
    /// directory, not the real home. Exit cleanup re-checks this, without
    /// freshness, before deleting anything.
    private static func ownsHome(
        _ home: URL, realHome: URL, temporaryDirectory: URL, ownerPID: pid_t
    ) -> Bool {
        let home = home.standardizedFileURL.resolvingSymlinksInPath()
        guard home.path != realHome.standardizedFileURL.resolvingSymlinksInPath().path else {
            return false
        }

        let temporary = temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard home.deletingLastPathComponent().path == temporary.path,
              home.lastPathComponent.hasPrefix(homePrefix) else {
            return false
        }

        let marker = try? String(
            contentsOf: home.appendingPathComponent(markerName), encoding: .utf8)
        return marker == String(ownerPID)
    }

    /// The account's home from the user database; CFFIXED_USER_HOME
    /// redirects every Foundation home lookup.
    static var realHome: URL {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            return URL(fileURLWithPath: NSHomeDirectory())
        }

        return URL(fileURLWithPath: String(cString: directory))
    }

    /// Copies the repo's built-in modes into the scratch ~/.velora/modes, as
    /// the engine would on first launch, so the Modes pane is not empty.
    private static func seedModes(intoHome home: URL) {
        guard let root = ResourceLocator.repoRoot else { return }
        let source = root.appendingPathComponent("engine/src/velora_engine/modes_builtin")
        let target = home.appendingPathComponent(".velora/modes", isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: source, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            try? FileManager.default.copyItem(
                at: file, to: target.appendingPathComponent(file.lastPathComponent))
        }
    }

    #if DEBUG
    // MARK: - Shots

    @MainActor
    private static func shootAll(into dir: URL) async {
        // Same store graph as `--snapshot`, but every default URL now
        // resolves inside the scratch home.
        let history = HistoryStore()
        SnapshotRenderer.seedFixtureHistory(history)
        let meetings = MeetingStore()
        SnapshotRenderer.seedFixtureMeeting(meetings)
        // An explicit device id: the default one lives in `.standard`.
        let dictionary = DictionaryRepository(deviceID: "window-snapshot")
        SnapshotRenderer.seedFixtureDictionary(dictionary)
        let sync = ICloudDictionarySync(repository: dictionary)
        let supervisor = EngineSupervisor()  // never started
        let processor = MeetingProcessor(supervisor: supervisor, store: meetings)
        let coordinator = MeetingCoordinator(
            store: meetings, processor: processor, sounds: SoundPlayer(),
            foregroundBusy: { true })
        let model = SettingsModel(supervisor: nil, dictionary: dictionary, dictionarySync: sync)

        // VELORA_WINDOW_SNAPSHOT_ONLY=hud|main|settings|onboarding shoots
        // one group, for quick before/after pairs.
        let only = ProcessInfo.processInfo.environment["VELORA_WINDOW_SNAPSHOT_ONLY"]
        func wants(_ group: String) -> Bool { only == nil || only == group }

        if wants("hud") {
            await shootHUD(into: dir)
        }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            if wants("main") {
                await shootMain(
                    model: model, history: history, meetings: meetings,
                    coordinator: coordinator, processor: processor,
                    suffix: suffix, into: dir)
            }
            if wants("settings") {
                await shootSettings(
                    model: model, history: history, meetings: meetings,
                    coordinator: coordinator, processor: processor, suffix: suffix, into: dir)
            }
            if wants("onboarding") {
                await shootOnboarding(suffix: suffix, into: dir)
            }
        }
    }

    /// Every pane at every size, built exactly as `MainWindowController`
    /// builds its window, then a shrink back to the smallest size and one
    /// below the minimum.
    @MainActor
    private static func shootMain(
        model: SettingsModel, history: HistoryStore, meetings: MeetingStore,
        coordinator: MeetingCoordinator, processor: MeetingProcessor,
        suffix: String, into dir: URL
    ) async {
        SnapshotRenderer.useRepoVersion()
        let selection = MainWindowSelection()
        let actions = MainWindowActions(openSetupAssistant: {})
        let root = MainRootView(
            model: model, selection: selection, supervisor: nil,
            history: history, meetings: meetings,
            meetingCoordinator: coordinator, meetingProcessor: processor,
            actions: actions)
        let window = MainWindowController.makeShellWindow(
            rootView: root, title: "Velora", size: mainSizes[0], minimumSize: mainMinimum)
        for size in mainSizes {
            window.setContentSize(size)
            window.center()
            for pane in MainPane.allCases {
                selection.pane = pane
                let name = "main-\(pane.rawValue)-\(Int(size.width))x\(Int(size.height))-\(suffix)"
                await shoot(window, name: name, into: dir)
            }

            // One mode's editor: the open request lands when the Modes pane
            // is rebuilt, hence the hop through History.
            selection.pane = .history
            await Task.yield()
            ModesViewModel.requestOpen("Code")
            selection.pane = .modes
            let editor = "main-modes-editor-\(Int(size.width))x\(Int(size.height))-\(suffix)"
            await shoot(window, name: editor, into: dir)
        }
        // One meeting's detail page: the open request lands when the
        // Meetings pane is rebuilt, hence the hop through History.
        window.setContentSize(mainSizes[0])
        if let meetingID = meetings.recentMetadata(limit: 1).first?.id {
            selection.pane = .history
            await Task.yield()
            MeetingsSettingsView.requestOpen(meetingID)
            selection.pane = .meetings
            await shoot(window, name: "main-meeting-detail-\(suffix)", into: dir)
            await shootMeetingQuestion(
                window, question: "acceptance criteria", name: "main-meeting-passages-\(suffix)", into: dir)
        }

        selection.pane = .history
        window.setContentSize(mainSizes[0])
        await shoot(window, name: "main-history-resized-back-\(suffix)", into: dir)

        window.setContentSize(belowMinimum)
        await shoot(window, name: "main-history-below-minimum-\(suffix)", into: dir)
        window.orderOut(nil)
    }

    /// The open meeting's Passages card with a question asked: scrolls to
    /// the card, types into its field (the field editor, so the binding
    /// updates as it does for a keystroke) and presses Return, then shoots
    /// the window. Nothing is activated.
    @MainActor
    private static func shootMeetingQuestion(
        _ window: NSWindow, question: String, name: String, into dir: URL
    ) async {
        window.orderFrontRegardless()
        try? await Task.sleep(for: settle)
        SnapshotRenderer.scrollToEnd(in: window.contentView)
        func field(in view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let text = view as? NSTextField, text.placeholderString?.hasPrefix("Search or ask about this meeting") == true {
                return text
            }
            for child in view.subviews {
                if let found = field(in: child) { return found }
            }
            return nil
        }
        if let field = field(in: window.contentView), window.makeFirstResponder(field),
           let editor = field.currentEditor() as? NSTextView {
            editor.insertText(question, replacementRange: editor.selectedRange())
            try? await Task.sleep(for: .milliseconds(200))
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try? await Task.sleep(for: settle)
        } else {
            print("window-snapshot: the Passages field was not found")
        }
        SnapshotRenderer.scrollToEnd(in: window.contentView)
        try? await Task.sleep(for: settle)
        capture(window, name: name, into: dir)
        release(window)
    }

    /// Settings in the real shell at both sizes, then deep-linked: the page
    /// scrolls to Language & models (the Writing backend card under it),
    /// Permissions, and Advanced opened.
    @MainActor
    private static func shootSettings(
        model: SettingsModel, history: HistoryStore, meetings: MeetingStore,
        coordinator: MeetingCoordinator, processor: MeetingProcessor,
        suffix: String, into dir: URL
    ) async {
        SnapshotRenderer.useRepoVersion()
        SettingsSnapshots.markEngineReady(model)  // as a real user's page shows it
        let selection = MainWindowSelection()
        selection.pane = .settings
        let root = MainRootView(
            model: model, selection: selection, supervisor: nil,
            history: history, meetings: meetings,
            meetingCoordinator: coordinator, meetingProcessor: processor,
            actions: MainWindowActions(openSetupAssistant: {}))
        let window = MainWindowController.makeShellWindow(
            rootView: root, title: "Velora", size: mainSizes[1], minimumSize: mainMinimum)
        await shoot(window, name: "main-settings-1180x760-\(suffix)", into: dir)
        window.setContentSize(mainSizes[0])
        await shoot(window, name: "main-settings-980x640-\(suffix)", into: dir)
        window.setContentSize(mainSizes[1])
        for section in [SettingsSection.models, .permissions, .advanced] {
            selection.settingsSection = section
            try? await Task.sleep(nanoseconds: 400_000_000)
            await shoot(window, name: "main-settings-\(section.rawValue)-\(suffix)", into: dir)
        }
        window.orderOut(nil)
    }

    /// The production onboarding window with a harness-owned model, so the
    /// step can be set without `show()` activating the app. Input
    /// Monitoring is skipped: its onAppear fires the system TCC prompt.
    @MainActor
    private static func shootOnboarding(suffix: String, into dir: URL) async {
        let controller = OnboardingWindowController()
        guard let window = controller.window else { return }
        for step in OnboardingModel.Step.allCases where step != .inputMonitoring {
            let model = OnboardingModel()
            model.step = step
            window.contentView = NSHostingView(rootView: OnboardingView(model: model))
            await shoot(window, name: "onboarding-\(step)-\(suffix)", into: dir)
        }
        window.orderOut(nil)
    }

    /// The real `HUDPanel` driven through a dictation: listening with a
    /// moving waveform, polishing, then inserted mid-morph and settled.
    @MainActor
    private static func shootHUD(into dir: URL) async {
        // Bottom-left keeps the harness pill off the installed app's
        // default bottom-right pill (scratch config only).
        AppConfig.shared.hudPosition = .bottomLeft
        let hud = HUDPanel()
        hud.model.beginSession(context: HUDSessionContext(
            appIcon: NSWorkspace.shared.icon(forFile: "/System/Applications/Notes.app"),
            modeName: "Notes", livePreview: false))
        hud.model.recordingStart = Date(timeIntervalSinceNow: -12)
        var phase = 0.0
        let levels = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
            phase += 0.2
            hud.model.levels.push((0..<WaveformLevelStore.halfCount).map { band in
                Float(0.35 + 0.3 * sin(phase + Double(band) * 0.7))
            })
        }
        RunLoop.main.add(levels, forMode: .common)
        defer { levels.invalidate() }

        // Launch order, as AppDelegate does it: the hosting view renders its
        // hidden state before the first transition. Transitioning in the
        // same turn as init skips HUDView's onChange and leaves the pill
        // transparent.
        try? await Task.sleep(for: settle)
        hud.applyPreferences()
        guard let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }) else {
            print("window-snapshot: HUD panel not on screen")
            return
        }
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-standby", into: dir)
        hud.transition(to: .listening)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-listening", into: dir)
        hud.transition(to: .transcribing)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-processing", into: dir)
        hud.transition(to: .inserted)
        try? await Task.sleep(for: .milliseconds(80))
        capture(panel, name: "hud-inserted-flash", into: dir)
        try? await Task.sleep(for: .milliseconds(170))
        capture(panel, name: "hud-inserted-morph", into: dir)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-inserted", into: dir)
        await shootHUDModes(hud, panel: panel, into: dir)
        panel.orderOut(nil)
    }

    /// The real panel following the mode: the idle pill naming the app, a
    /// chip that changes while recording (the case that clipped the pill), the
    /// strip, the live card's badges, the Retry strip, and the rule offer.
    @MainActor
    private static func shootHUDModes(_ hud: HUDPanel, panel: NSWindow, into dir: URL) async {
        func icon(_ path: String) -> NSImage { NSWorkspace.shared.icon(forFile: path) }
        let notes = icon("/System/Applications/Notes.app")
        let terminal = icon("/System/Applications/Utilities/Terminal.app")
        let mail = icon("/System/Applications/Mail.app")
        let modes = ModeRules.switchOrder([
            ModeChoice(name: "Default"), ModeChoice(name: "Code", symbol: "chevron.left.forwardslash.chevron.right"),
            ModeChoice(name: "Email", symbol: "envelope"), ModeChoice(name: "Message", symbol: "bubble.left"),
            ModeChoice(name: "Note", symbol: "note.text"), ModeChoice(name: "Terminal", symbol: "terminal"),
        ])
        func chip(_ image: NSImage, _ mode: String, site: String? = nil, live: Bool = false) -> HUDSessionContext {
            HUDSessionContext(
                appIcon: image, appID: "snapshot", modeName: mode, siteName: site,
                livePreview: live, switchable: true)
        }

        hud.transition(to: .hidden(.cancel))
        try? await Task.sleep(for: settle)
        hud.model.standbyContext = chip(notes, "Note")
        hud.model.pointerOverStandby = true
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-standby-hover", into: dir)
        hud.model.pointerOverStandby = false

        // The chip changes after the pill is up: the pill must follow it.
        hud.model.beginSession(context: chip(terminal, "Note"))
        hud.model.recordingStart = Date(timeIntervalSinceNow: -15)
        hud.transition(to: .listening)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-recording-short", into: dir)
        hud.model.sessionContext = chip(terminal, "A Very Long Custom Mode Name For Reviews", site: "github.com")
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-recording-chip-changed", into: dir)
        hud.model.recordingStart = Date(timeIntervalSinceNow: -(10 * 3_600 + 125))
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-recording-hours", into: dir)
        hud.model.recordingStart = Date(timeIntervalSinceNow: -9)
        hud.model.sessionContext = chip(mail, "Email")
        hud.setStrip(HUDModeStrip(kind: .choose, modes: modes, selectedName: "Email"))
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-recording-strip", into: dir)
        hud.setStrip(nil)

        hud.model.sessionContext = chip(mail, "Email", live: true)
        hud.model.liveTranscript = "Thanks for the update, let's go with the second option."
        hud.model.contextBadges = HUDContextBadges(app: true, selection: true, clipboard: true)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-live-badges", into: dir)
        hud.setStrip(HUDModeStrip(kind: .choose, modes: modes, selectedName: "Email"))
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-live-strip", into: dir)
        hud.setStrip(nil)
        hud.model.liveTranscript = ""

        hud.model.sessionContext = chip(notes, "Note").with(switchable: false)
        hud.transition(to: .transcribing)
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-processing", into: dir)
        hud.transition(to: .inserted)
        try? await Task.sleep(for: settle)
        hud.transition(to: .hidden(.success))
        try? await Task.sleep(for: settle)
        hud.setStrip(HUDModeStrip(kind: .retry, modes: modes, selectedName: "Note"))
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-retry-strip", into: dir)
        hud.setStrip(nil)
        hud.transition(to: .ruleOffer(mode: "Note", appName: "Notes", bundleID: "com.apple.Notes"))
        try? await Task.sleep(for: settle)
        capture(panel, name: "hud-mode-rule-offer", into: dir)
        hud.transition(to: .hidden(.cancel))
        try? await Task.sleep(for: settle)
    }

    // MARK: - Capture

    @MainActor
    private static func shoot(_ window: NSWindow, name: String, into dir: URL) async {
        if window.isVisible {
            window.makeFirstResponder(nil)  // as a fresh order-in leaves a shell window
        }
        window.orderFrontRegardless()
        try? await Task.sleep(for: settle)
        capture(window, name: name, into: dir)
        release(window)
    }

    /// On screen, a window orders out after its shot so it shows only while
    /// it is shot. Parked, it stays ordered in: nobody sees it, and a window
    /// resized while ordered out comes back magnified by new size / old size
    /// when the window server holds a transform on it, as it does for every
    /// window behind a locked screen (measured on macOS 27.2). Resized while
    /// ordered in, it is right either way.
    @MainActor
    private static func release(_ window: NSWindow) {
        if !HeadlessWindows.isInstalled {
            window.orderOut(nil)
        }
    }

    /// Saves this one window's window-server image: the window alone at its
    /// backing scale, without its shadow, wherever it sits.
    @MainActor
    private static func capture(_ window: NSWindow, name: String, into dir: URL) {
        restScrollers(in: window)
        let url = dir.appendingPathComponent("\(name).png")
        shots += 1
        var source: String
        if let image = HeadlessWindows.image(of: window), !isBlank(image),
           let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
           (try? png.write(to: url)) != nil {
            // A locked screen shrinks every window in the session; the
            // image is still the real render, at that scale.
            let scale = Double(image.width) / Double(window.frame.width)
            source = String(format: "%dx%d px @%.2gx", image.width, image.height, scale)
            if abs(scale - Double(window.backingScaleFactor)) > 0.01 {
                source += " (the screen is locked: the window server scales windows down)"
            }
        } else {
            // The window server gives no image of a window behind a locked
            // screen that sits over a display (`--onscreen`). Draw the
            // window's frame view instead: layout, type and traffic lights
            // show, but no corners, glass or vibrancy.
            renderOffscreen(window, to: url)
            fallbacks += 1
            source = "drawn offscreen: no window-server image"
        }
        print("window-snapshot \(name) id \(window.windowNumber) \(trafficLights(window)) [\(source)]")
    }

    /// Whether every pixel is one colour, judged on a 32 × 32 reduction.
    private static func isBlank(_ image: CGImage) -> Bool {
        let side = 32
        var pixels = [UInt32](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return !drawn || pixels.allSatisfy { $0 == pixels[0] }
    }

    /// Puts every overlay scroller in the window at rest. A window that has
    /// just appeared flashes its overlay scrollers (the first one in a
    /// process stays lit through the settle), and the owner reads these
    /// renders as the app's resting look, where an overlay thumb is
    /// invisible. A legacy-style scroller is left alone: its always-visible
    /// track is a real defect the render should show.
    @MainActor
    private static func restScrollers(in window: NSWindow) {
        func walk(_ view: NSView) {
            if let scrollView = view as? NSScrollView, scrollView.scrollerStyle == .overlay {
                scrollView.verticalScroller?.alphaValue = 0
                scrollView.horizontalScroller?.alphaValue = 0
            }
            view.subviews.forEach(walk)
        }
        if let root = window.contentView?.superview ?? window.contentView {
            walk(root)
        }
        window.displayIfNeeded()
    }

    @MainActor
    private static func renderOffscreen(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The close button in window points, y down from the top edge — the
    /// numbers to hold against the rail corner and the pane title.
    @MainActor
    private static func trafficLights(_ window: NSWindow) -> String {
        guard let close = window.standardWindowButton(.closeButton),
              let container = close.superview,
              !close.isHidden else {
            return "size \(window.frame.size)"
        }
        let frame = container.convert(close.frame, to: nil)
        let height = window.frame.height
        return String(
            format: "size %.0fx%.0f close x %.1f top %.1f midY %.1f",
            window.frame.width, height, frame.minX, height - frame.maxY, height - frame.midY)
    }
    #endif
}
#endif
