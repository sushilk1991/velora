#if DEBUG && !VELORA_DISTRIBUTION
import AppKit
import SwiftUI

/// Headless UI snapshots: `Velora --snapshot <dir>` renders the HUD states,
/// every main-window pane and every Settings tab to PNGs without needing Screen Recording permission —
/// the CLI-era answer to "open the screenshot before calling it done".
/// Windows are created but never ordered onto the screen; rendering goes
/// through `NSView.cacheDisplay`, so nothing flashes in front of the user.
/// Debug builds only. It runs in `--window-snapshot`'s scratch home, so its
/// stores, settings, modes, log and defaults are fixtures, never the
/// owner's ~/.velora or defaults domain.
enum SnapshotRenderer {
    static func run(outputDir: String) -> Never {
        WindowSnapshot.enterScratchHome(label: "snapshot")

        // Lands in the scratch home's velora-app.log, never the live one; the
        // output path makes the run findable there.
        veloraLog("Velora: snapshot rendering to \(outputDir)")

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // VELORA_SNAPSHOT_APPEARANCE=light|dark forces both themes to be
        // checkable from the CLI regardless of the system setting.
        switch ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_APPEARANCE"] {
        case "light": app.appearance = NSAppearance(named: .aqua)
        case "dark": app.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let dir = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        DispatchQueue.main.async {
            useRepoVersion()
            // VELORA_SNAPSHOT_ONLY=dictionary renders just the Dictionary.
            if ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_ONLY"] == "dictionary" {
                renderDictionary(into: dir)
                exit(0)
            }
            // VELORA_SNAPSHOT_ONLY=modes renders just the Modes studio.
            if ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_ONLY"] == "modes" {
                ModesSnapshots.renderOnly(into: dir)
                exit(0)
            }
            // VELORA_SNAPSHOT_ONLY=settings renders just the one-page Settings.
            if ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_ONLY"] == "settings" {
                SettingsSnapshots.renderOnly(into: dir)
                exit(0)
            }
            renderModelSwitch(into: dir)
            // VELORA_SNAPSHOT_ONLY=model-switch renders just the new-models
            // announcement and the Models page mid-switch.
            if ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_ONLY"] == "model-switch" {
                exit(0)
            }
            renderHUDStates(into: dir)
            // VELORA_SNAPSHOT_ONLY=hud renders just the pill's states.
            if ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_ONLY"] == "hud" {
                exit(0)
            }
            renderSidebarRows(into: dir)
            renderUpdateWindow(into: dir)
            renderOnboarding(into: dir)
            renderShellWindows(into: dir)
            renderMeetingNotes(into: dir) { exit(0) }
        }
        app.run()
        exit(1)  // app.run never returns; keep the signature honest
    }

    // MARK: - HUD

    @MainActor
    private static func renderHUDStates(into dir: URL) {
        let cases: [(String, HUDState)] = [
            ("hud-standby", .standby),
            ("hud-listening", .listening),
            ("hud-stream-preview", .listening),
            ("hud-listening-text", .listening),
            ("hud-listening-9m", .listening),
            ("hud-listening-10m", .listening),
            ("hud-listening-max", .listening),
            ("hud-listening-max-code", .listening),
            ("hud-listening-max-text", .listening),
            ("hud-listening-long-mode", .listening),
            ("hud-listening-hour", .listening),
            ("hud-listening-day", .listening),
            ("hud-meeting-suggestion", .meetingSuggestion(
                title: "Harshi Ko", source: "Google Meet")),
            ("hud-meeting-suggestion-long", .meetingSuggestion(
                title: "Quarterly product planning with the leadership team",
                source: "Microsoft Teams")),
            ("hud-meeting-end", .meetingEnd(title: "Harshi Ko")),
            ("hud-meeting-silent", .meetingEnd(title: "Harshi Ko", silent: true)),
            ("hud-meeting", .meeting(title: "Design review", systemAudio: true)),
            ("hud-meeting-hour", .meeting(title: "Design review", systemAudio: true)),
            ("hud-meeting-mic-only", .meeting(title: "Design review", systemAudio: false)),
            ("hud-inserted", .inserted),
            ("hud-learned", .learned(wrong: "valora", right: "Velora")),
            ("hud-error", .error("Microphone disconnected")),
            ("hud-proofread-diff", .diff(
                symbol: "text.badge.checkmark",
                message: "Spelling and grammar fixed",
                segments: TextDiff.words(
                    from: "Their going too the stor tomorow, i think its fine",
                    to: "They're going to the store tomorrow. I think it's fine."
                ).excerpt())),
            ("hud-proofread-diff-short", .diff(
                symbol: "text.badge.checkmark",
                message: "Spelling and grammar fixed",
                segments: TextDiff.words(from: "Thanks for you help.", to: "Thanks for your help.")
                    .excerpt())),
            ("hud-proofread-diff-clipboard", .diff(
                symbol: "doc.on.clipboard",
                message: "Proofread text on clipboard",
                segments: TextDiff.words(
                    from: "The quarterly report is attached and teh numbers for "
                        + "march look good overall but the forecast for q3 need "
                        + "another review before we sends it to finance on monday",
                    to: "The quarterly report is attached, and the numbers for "
                        + "March look good overall, but the forecast for Q3 needs "
                        + "another review before we send it to finance on Monday."
                ).excerpt())),
            ("hud-action-reading", .notice(
                symbol: "wand.and.stars",
                message: ActionProgress.readingScreen.hudMessage)),
            ("hud-action-planning", .notice(
                symbol: "wand.and.stars",
                message: ActionProgress.planning(turn: 2).hudMessage)),
            ("hud-action-executing", .notice(
                symbol: "wand.and.stars",
                message: ActionProgress.executing(
                    step: 2, total: 4, description: "Press “Shivangi Gupta”").hudMessage)),
            ("hud-action-retrying", .notice(
                symbol: "wand.and.stars",
                message: ActionProgress.retrying("the control moved").hudMessage)),
            ("hud-action-result-verified", .actionResult(
                id: "action-verified",
                status: .verified,
                symbol: "checkmark.circle.fill",
                message: "Done · Send Hi to Gaurav Singh Bissain",
                appName: "Slack")),
            ("hud-action-confirm", .actionConfirm(
                title: "Send this in Slack?",
                detail: "“I'm 5 min late” · Priya Sharma (DM)")),
            ("hud-action-confirm-message", .actionConfirm(
                title: "Send this in Slack?",
                detail: "“Hi Priya, the build is green and the release notes are ready. Could you look "
                    + "over the pricing section before 4? I'll send it to the team after.” · Priya Sharma (DM)")),
            ("hud-action-confirm-longest", .actionConfirm(
                title: "Hand this to claude?",
                detail: ActionHold.whole(String(repeating: "Fix the failing login test, then run the suite again. ", count: 9)
                    + "Do not touch the release notes. · in ~/Code/app") ?? "too long")),
            ("hud-action-confirm-long", .actionConfirm(
                title: "Run this command?",
                detail: "git push --force-with-lease origin agent/a-branch-with-a-long-name && gh pr create --fill")),
            ("hud-action-result-unverified", .actionResult(
                id: "action-unverified",
                status: .unverified,
                symbol: "paperplane.fill",
                message: "Could not verify the recipient",
                appName: "Slack")),
            ("hud-action-failed", .error("The selected conversation changed")),
        ]
        for (name, state) in cases {
            let model = HUDModel()
            model.state = state
            model.edge = .trailing
            if name == "hud-action-failed" {
                model.retryTitle = "Retry Action"
                model.onRetry = {}
            }
            if state == .listening {
                let elapsed: TimeInterval
                switch name {
                case "hud-listening-text": elapsed = 5
                case "hud-listening-9m": elapsed = 599
                case "hud-listening-10m": elapsed = 600
                case "hud-listening-max",
                     "hud-listening-max-code",
                     "hud-listening-max-text",
                     "hud-listening-long-mode":
                    elapsed = 3_599
                case "hud-listening-hour": elapsed = 3_723
                case "hud-listening-day": elapsed = 86_400
                default: elapsed = 15
                }
                model.recordingStart = Date(timeIntervalSinceNow: -elapsed)
                let context: (appPath: String, modeName: String)
                switch name {
                case "hud-listening-text":
                    context = ("/Applications/ChatGPT.app", "Text")
                case "hud-listening-max-code":
                    context = ("/Applications/Xcode.app", "Code")
                case "hud-listening-max-text":
                    context = ("/System/Applications/TextEdit.app", "Text")
                case "hud-listening-long-mode":
                    context = (
                        "/System/Applications/Utilities/Terminal.app",
                        "A Very Long Custom Mode Name")
                default:
                    context = (
                        "/System/Applications/Utilities/Terminal.app",
                        "Terminal")
                }
                let appIcon = name == "hud-listening-text"
                    ? NSRunningApplication.runningApplications(
                        withBundleIdentifier: "com.openai.codex").first?.icon
                    : nil
                model.sessionContext = HUDSessionContext(
                    appIcon: appIcon
                        ?? NSWorkspace.shared.icon(forFile: context.appPath),
                    modeName: name == "hud-stream-preview"
                        ? "Stream Preview" : context.modeName,
                    livePreview: name == "hud-stream-preview")
                if name == "hud-stream-preview" {
                    model.liveTranscript =
                        "Let's meet at 6 p.m. and review the launch notes."
                }
            }
            if case .meeting = state {
                model.recordingStart = Date(
                    timeIntervalSinceNow: name == "hud-meeting-hour" ? -14_400 : -372)
            }
            // Force the exact light-appearance case that previously washed the
            // glass HUD out over pale Terminal and browser backgrounds.
            let view = NSHostingView(
                rootView: ZStack {
                    // Simulate the pale Terminal/browser surface from the
                    // reported regression; a transparent offscreen window can
                    // otherwise render black on a dark-system Mac.
                    Color(red: 0.95, green: 0.94, blue: 0.91)
                    HUDView(model: model)
                }
                .environment(\.colorScheme, .light)
            )
            snapshot(view, size: HUDPanel.panelSize, name: name, dir: dir)
        }
        renderHUDModeStates(into: dir)
    }

    /// The pill as the mode work shapes it: the idle pill naming the app and
    /// mode, recording with short and long names and long timers, the strip
    /// open, the live card with its context badges, processing, done, the
    /// Retry strip and the rule offer. Follows VELORA_SNAPSHOT_APPEARANCE.
    @MainActor
    private static func renderHUDModeStates(into dir: URL) {
        let dark = ProcessInfo.processInfo.environment["VELORA_SNAPSHOT_APPEARANCE"] == "dark"
        func icon(_ path: String) -> NSImage { NSWorkspace.shared.icon(forFile: path) }
        let terminal = icon("/System/Applications/Utilities/Terminal.app")
        let notes = icon("/System/Applications/Notes.app")
        let mail = icon("/System/Applications/Mail.app")
        let safari = icon("/Applications/Safari.app")
        let modes = ModeRules.switchOrder([
            ModeChoice(name: "Default", symbol: "slider.horizontal.3"),
            ModeChoice(name: "Code", symbol: "chevron.left.forwardslash.chevron.right"),
            ModeChoice(name: "Email", symbol: "envelope"),
            ModeChoice(name: "Message", symbol: "bubble.left"),
            ModeChoice(name: "Note", symbol: "note.text"),
            ModeChoice(name: "Terminal", symbol: "terminal"),
        ])
        func context(
            _ image: NSImage, _ mode: String, site: String? = nil, live: Bool = false,
            sends: Bool = false, switchable: Bool = true
        ) -> HUDSessionContext {
            HUDSessionContext(
                appIcon: image, appID: "snapshot", modeName: mode, siteName: site,
                livePreview: live, autoSend: sends, switchable: switchable)
        }
        let cases: [(String, (HUDModel) -> Void)] = [
            ("hud-mode-standby-hover", { m in
                m.state = .standby
                m.standbyContext = context(notes, "Note")
                m.pointerOverStandby = true
            }),
            ("hud-mode-standby-hover-site", { m in
                m.state = .standby
                m.standbyContext = context(safari, "Pulls", site: "github.com")
                m.pointerOverStandby = true
            }),
            ("hud-mode-standby-hover-long", { m in
                m.state = .standby
                m.standbyContext = context(terminal, "A Very Long Custom Mode Name For Reviews")
                m.pointerOverStandby = true
            }),
            ("hud-mode-recording-short", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -15)
                m.sessionContext = context(terminal, "Note")
            }),
            ("hud-mode-recording-site", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -42)
                m.sessionContext = context(safari, "Pulls", site: "github.com")
            }),
            ("hud-send-held", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -15)
                m.sessionContext = context(notes, "Message", live: true, sends: true)
                m.liveTranscript = "Running five minutes late, start without me."
            }),
            ("hud-send-locked", { m in
                m.state = .listening
                m.recordingLocked = true
                m.recordingStart = Date(timeIntervalSinceNow: -15)
                m.sessionContext = context(notes, "A Very Long Custom Mode Name For Reviews", live: true, sends: true)
                m.activeInputBadge = "AirPods HD"
                m.liveTranscript = "Running five minutes late, start without me."
            }),
            ("hud-mode-recording-long", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -15)
                m.sessionContext = context(terminal, "A Very Long Custom Mode Name For Reviews")
            }),
            ("hud-mode-recording-hours", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -(10 * 3_600 + 125))
                m.sessionContext = context(mail, "A Very Long Custom Mode Name For Reviews", site: "mail.google.com")
            }),
            ("hud-mode-recording-strip", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -9)
                m.sessionContext = context(mail, "Email")
                m.strip = HUDModeStrip(kind: .choose, modes: modes, selectedName: "Email")
            }),
            ("hud-mode-live-badges", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -21)
                m.sessionContext = context(mail, "Email", live: true)
                m.liveTranscript = "Thanks for the update, let's go with the second option."
                m.contextBadges = HUDContextBadges(app: true, selection: true, clipboard: true)
            }),
            ("hud-mode-live-strip", { m in
                m.state = .listening
                m.recordingStart = Date(timeIntervalSinceNow: -21)
                m.sessionContext = context(terminal, "Code", live: true)
                m.liveTranscript = "Rename the helper and add a unit test."
                m.contextBadges = HUDContextBadges(app: true, selection: false, clipboard: true)
                m.strip = HUDModeStrip(kind: .choose, modes: modes, selectedName: "Code")
            }),
            ("hud-mode-processing", { m in
                m.state = .transcribing
                m.recordingStart = Date(timeIntervalSinceNow: -12)
                m.sessionContext = context(notes, "Note", switchable: false)
                m.transcribeProgress = "Transcribing…"
            }),
            ("hud-mode-processing-steps", { m in
                m.state = .transcribing
                m.recordingStart = Date(timeIntervalSinceNow: -95)
                m.sessionContext = context(mail, "Email", switchable: false)
                m.showsMultiStepProgress = true
                m.transcribeProgress = "Transcribing…"
            }),
            ("hud-mode-done", { m in m.state = .inserted }),
            ("hud-mode-retry-strip", { m in
                m.state = .standby
                m.strip = HUDModeStrip(kind: .retry, modes: modes, selectedName: "Note")
            }),
            ("hud-mode-rule-offer", { m in
                m.state = .ruleOffer(mode: "Note", appName: "Notes", bundleID: "com.apple.Notes")
                m.sessionContext = context(notes, "Note")
            }),
            ("hud-mode-rule-offer-long", { m in
                m.state = .ruleOffer(
                    mode: "A Very Long Custom Mode Name", appName: "Visual Studio Code",
                    bundleID: "com.microsoft.VSCode")
            }),
        ]
        for (name, configure) in cases {
            let model = HUDModel()
            model.edge = .center
            configure(model)
            let view = NSHostingView(rootView: ZStack {
                dark ? Color(red: 0.10, green: 0.11, blue: 0.13)
                    : Color(red: 0.95, green: 0.94, blue: 0.91)
                HUDView(model: model)
            }.environment(\.colorScheme, dark ? .dark : .light))
            snapshot(view, size: HUDPanel.panelSize, name: name, dir: dir)
        }
    }

    // MARK: - Update window

    @MainActor
    private static func renderUpdateWindow(into dir: URL) {
        renderUpdateWindow(
            state: .idle, installsWhenReady: false,
            name: "software-update", into: dir)
        renderUpdateWindow(
            state: .downloading(version: "9.9.9", progress: 0.42),
            installsWhenReady: false,
            name: "software-update-auto-downloading", into: dir)
        renderUpdateWindow(
            state: .ready(version: "9.9.9"),
            installsWhenReady: true,
            name: "software-update-waiting", into: dir)
    }

    @MainActor
    private static func renderUpdateWindow(
        state: UpdateInstaller.State,
        installsWhenReady: Bool,
        name: String,
        into dir: URL
    ) {
        let model = UpdateWindowModel(preview: .init(
            installerState: state,
            installsWhenReady: installsWhenReady,
            installBlocker: nil))
        model.present(sampleUpdateRelease)
        let view = NSHostingView(rootView: UpdateWindowView(model: model))
        snapshot(
            view, size: UpdateWindowController.contentSize,
            name: name, dir: dir)
    }

    private static var sampleUpdateRelease: UpdateChecker.Release {
        UpdateChecker.Release(
            version: "9.9.9",
            page: URL(string: "https://github.com/sushilk1991/velora/releases/tag/v9.9.9")!,
            notes: """
            ## Features & Improvements

            - Added a complete release-notes window for every update.
            - Install Update now downloads, verifies, installs, and relaunches in one step.

            ## Fixes

            - Removed the duplicate Install or Discard decision after verification.
            - Skip This Version hides a release until the next one ships.
            """,
            publishedAt: Date(timeIntervalSince1970: 1_775_000_000),
            asset: .init(
                name: "Velora-9.9.9.dmg",
                url: URL(string: "https://github.com/sushilk1991/velora/releases/download/v9.9.9/Velora-9.9.9.dmg")!,
                size: 42))
    }

    // MARK: - Model switch

    /// `model-upgrade-prompt.png`: the post-update announcement with both
    /// cards. `settings-models-downloading.png`: Models mid-switch from
    /// Whisper Turbo to Cohere Nano — the moved checkmark, inline progress
    /// with time left and Cancel, "Active until ready" on the old row, and
    /// "Downloaded" on a cached one.
    @MainActor
    private static func renderModelSwitch(into dir: URL) {
        let turbo = "mlx-community/whisper-large-v3-turbo"
        let offer = ModelUpgradePromptPolicy.offer(
            onboardedBeforeLaunch: true, seenMilestone: nil, sttModel: turbo,
            cleanupEnabled: true, cleanupModel: CleanupModel.maxAccuracy8BitID,
            languageScope: "english", ramGB: 16)!
        let prompt = ModelUpgradePromptModel(offer: offer)
        let promptView = NSHostingView(rootView: ModelUpgradePromptView(model: prompt))
        let fitting = promptView.fittingSize
        snapshot(promptView, size: NSSize(width: ModelUpgradePromptView.width, height: fitting.height),
                 name: "model-upgrade-prompt", dir: dir)

        let config = AppConfig.shared
        let (savedSpeech, savedScope, savedWriting) = (config.sttModel, config.languageScope, config.cleanupEnabled)
        // The full run renders every other pane after this; leave its fixtures as found.
        defer {
            config.sttModel = savedSpeech
            config.languageScope = savedScope
            config.cleanupEnabled = savedWriting
        }
        config.sttModel = turbo
        config.languageScope = "english"
        let dictionary = DictionaryRepository(deviceID: "snapshot-models")
        let model = SettingsModel(
            supervisor: nil, dictionary: dictionary,
            dictionarySync: ICloudDictionarySync(repository: dictionary))
        model.cleanupEnabled = true
        let downloads = model.downloads
        var clock = Date(timeIntervalSince1970: 1_000)
        downloads.now = { clock }
        downloads.connect()
        func item(_ id: String, _ state: String, _ bytes: Int64, _ total: Int64?, kind: String = "stt",
                  active: String?) -> [String: Any] {
            ["model": id, "kind": kind, "revision": NSNull(), "attempt": "snapshot", "state": state,
             "bytes_received": bytes, "bytes_total": total.map { $0 as Any } ?? NSNull(),
             "retry_index": 0, "retry_at": NSNull(), "error": NSNull(), "resume": "none",
             "retry_allowed": false, "restart_allowed": false,
             "active_model": active.map { $0 as Any } ?? NSNull()]
        }
        func wire(_ items: [[String: Any]], _ sequence: Int) -> DownloadSnapshot {
            DownloadSnapshot.parse(["event": "download_status", "schema": 1, "engine_id": "snapshot",
                                    "sequence": sequence, "snapshot": true, "downloads": items])!
        }
        let lfm3 = CleanupModel.recommendedFastID
        _ = downloads.apply(wire([
            item(turbo, "ready", 1, 1, active: turbo),
            item(lfm3, "ready", 1, 1, kind: "cleanup", active: lfm3),
        ], 1))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        downloads.select(model: STTModel.cohereNanoID, kind: .stt)
        for (step, bytes) in [Int64(20_000_000), 80_000_000, 142_000_000].enumerated() {
            clock = clock.addingTimeInterval(1)
            _ = downloads.apply(wire([
                item(turbo, "ready", 1, 1, active: turbo),
                item(lfm3, "ready", 1, 1, kind: "cleanup", active: lfm3),
                item(STTModel.cohereNanoID, "downloading", bytes, 340_000_000, active: turbo),
            ], step + 2))
        }
        let cached = [
            ModelStorage.CachedModel(id: turbo, directory: URL(fileURLWithPath: "/tmp"), bytes: 1_600_000_000),
            ModelStorage.CachedModel(id: "mlx-community/Qwen3-ASR-1.7B-4bit",
                                     directory: URL(fileURLWithPath: "/tmp"), bytes: 1_600_000_000),
            ModelStorage.CachedModel(id: lfm3, directory: URL(fileURLWithPath: "/tmp"), bytes: 1_100_000_000),
        ]
        let page = NSHostingView(rootView: ModelSettingsView(model: model, previewCachedModels: cached, speechExpanded: true)
            .background(VeloraPanel.canvas))
        snapshot(page, size: NSSize(width: 980, height: 1180), name: "settings-models-downloading", dir: dir,
                 settle: 1.2)  // the storage `.task` and download reconcile hop land first
    }

    // MARK: - Onboarding

    /// One `onboarding-<step>.png` per step, at the window's 640×520, so the
    /// canvas, serif titles and capsule buttons can be checked in both themes.
    @MainActor
    private static func renderOnboarding(into dir: URL) {
        let size = NSSize(width: 640, height: 520)
        for step in OnboardingModel.Step.allCases {
            let model = OnboardingModel()
            model.step = step
            let view = NSHostingView(rootView: OnboardingView(model: model))
            snapshot(view, size: size, name: "onboarding-\(step)", dir: dir)
        }
    }

    // MARK: - Sidebar rows

    /// The sidebar's glass doesn't survive offscreen cacheDisplay, so the
    /// real rows (tile, title, key hint, selection) are also drawn in a
    /// plain context where every pixel is faithful. One strip per selected
    /// pane, without and with keyboard focus: the selected row is the
    /// neutral pill both times, and focus adds only the thin accent ring.
    @MainActor
    private static func renderSidebarRows(into dir: URL) {
        for selected in [MainPane.modes, .stats, .dictionary] {
            for (focus, suffix) in [(SidebarFocus.inactive, ""), (.focused, "-focused")] {
                let rows = VStack(alignment: .leading, spacing: WindowShellMetrics.rowSpacing) {
                    ForEach(MainPane.allCases) { pane in
                        SidebarRow(
                            symbol: pane.symbol, title: pane.title,
                            selected: pane == selected, focus: focus, tint: pane.tint
                        ) {
                            Kbd(pane.shortcutHint, style: .ghost)
                        }
                    }
                }
                .padding(VeloraSpacing.s)
                .frame(width: WindowShellMetrics.sidebarWidth - 2 * WindowShellMetrics.railInset)
                .background(VeloraPanel.canvas)
                snapshot(
                    NSHostingView(rootView: rows), size: NSSize(width: 184, height: 222),
                    name: "sidebar-rows-\(selected.rawValue)\(suffix)", dir: dir)
            }
        }
    }

    // MARK: - Main + Settings windows

    /// Renders the main window once per `MainPane` (`main-<pane>.png`) and
    /// at its minimum size, in production-sized windows with the shell's
    /// own chrome.
    @MainActor
    private static func renderShellWindows(into dir: URL) {
        useRepoVersion()
        // The scratch home's stores start empty; seed what `--window-snapshot`
        // seeds so the panes draw content.
        let history = HistoryStore()
        seedFixtureHistory(history)
        // An explicit device id: the default one lives in `.standard`.
        let dictionary = DictionaryRepository(deviceID: "snapshot")
        seedFixtureDictionary(dictionary)
        let sync = ICloudDictionarySync(repository: dictionary)
        let meetings = MeetingStore()
        let meetingID = seedFixtureMeeting(meetings)
        let supervisor = EngineSupervisor()  // never started — status stays idle
        let processor = MeetingProcessor(supervisor: supervisor, store: meetings)
        let coordinator = MeetingCoordinator(
            store: meetings, processor: processor, sounds: SoundPlayer(),
            foregroundBusy: { true })
        let model = SettingsModel(
            supervisor: nil, dictionary: dictionary, dictionarySync: sync)
        // Up to date, whatever this machine's update checker last cached, so
        // the Updates row always renders Check Now beside its status.
        model.availableUpdate = nil
        model.updateCheckStatus = SettingsModel.statusAfterSuccessfulUpdateCheck(
            availableUpdate: nil, currentVersion: VeloraAppInfo.shortVersion)

        // History's stats strip loads on appear; the nested runloop below
        // never drains the background reload, so let the load run inline.
        StatsViewModel.loadsInline = true
        // `cacheDisplay` drops Swift Charts axes and marks; draw charts
        // through ImageRenderer instead (StatsChartBox).
        StatsSnapshot.rasterizesCharts = true
        let mainSelection = MainWindowSelection()
        let sidebarFocus = SidebarFocusSwitch()
        let mainRoot = SidebarFocusSwitched(
            state: sidebarFocus,
            content: MainRootView(
                model: model, selection: mainSelection, supervisor: nil,
                history: history, meetings: meetings,
                meetingCoordinator: coordinator, meetingProcessor: processor,
                actions: MainWindowActions(openSetupAssistant: {})))
        let mainWindow = shellWindow(root: mainRoot, size: NSSize(width: 1180, height: 760))
        for pane in MainPane.allCases {
            mainSelection.pane = pane
            writeShell(mainWindow, name: "main-\(pane.rawValue)", into: dir)
        }
        // The sidebar as it looks with keyboard focus, which no snapshot
        // window can have: the selected row keeps its neutral pill and
        // gains the accent ring, on the blue, amber and green tiles.
        sidebarFocus.focus = .focused
        for pane in [MainPane.modes, .stats, .dictionary] {
            mainSelection.pane = pane
            writeShell(mainWindow, name: "sidebar-focused-\(pane.rawValue)", into: dir)
        }
        sidebarFocus.focus = nil
        // Stats scrolled to its end: the calendar, the learning card and
        // the share card with its three actions.
        mainSelection.pane = .stats
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        scrollToEnd(in: mainWindow.contentView)
        writeShell(mainWindow, name: "main-stats-lower", into: dir)
        // Dictionary scrolled to its end: the last rows, built by the lazy
        // list, above the pinned sync footer.
        mainSelection.pane = .dictionary
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        scrollToEnd(in: mainWindow.contentView)
        writeShell(mainWindow, name: "main-dictionary-end", into: dir)
        // Every pane at the window's minimum size (MainWindowController's
        // contentMinSize): the six sidebar rows and the footer, engine
        // line over update line, must stay whole.
        mainWindow.setContentSize(NSSize(width: 960, height: 620))
        for pane in [MainPane.history, .stats, .meetings, .settings] {
            mainSelection.pane = pane
            writeShell(mainWindow, name: "main-\(pane.rawValue)-min", into: dir)
        }
        renderBusyHistory(
            model: model, meetings: meetings, coordinator: coordinator,
            processor: processor, into: dir)

        // One meeting's detail page, then the preferences popover's two
        // pages (a popover is its own window, so its content draws alone).
        mainWindow.setContentSize(NSSize(width: 1180, height: 760))
        mainSelection.pane = .modes
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        MeetingsSettingsView.requestOpen(meetingID)
        mainSelection.pane = .meetings
        writeShell(mainWindow, name: "main-meeting-detail", into: dir)
        for (page, name) in [(false, "meeting-preferences"), (true, "meeting-notes-prompt")] {
            let content: AnyView = page
                ? AnyView(MeetingNotesPromptPage(model: model, done: {}).frame(width: MeetingPreferencesPopover.width))
                : AnyView(MeetingPreferencesPopover(model: model, coordinator: coordinator))
            snapshot(
                NSHostingView(rootView: content.padding(VeloraSpacing.m).background(VeloraPanel.canvas)),
                size: NSSize(width: MeetingPreferencesPopover.width + 2 * VeloraSpacing.m, height: 380),
                name: name, dir: dir)
        }
        renderSidebarFooter(model: model, into: dir)

        // Settings inside the one main shell, wide (1440 × 900) breakpoint proof.
        mainSelection.pane = .settings
        mainWindow.setContentSize(NSSize(width: 1440, height: 900))
        writeShell(mainWindow, name: "settings-wide", into: dir)

        // Onboarding's microphone step: the permission card plus the device
        // check, inside the real 640 × 520 onboarding window. The card is new
        // UI, so it gets the same "does it fit" check as the shell panes.
        // Both states: the denied step is the first thing a new user sees, and
        // the ready step carries the longest diagnostic ("Using … (system
        // default)") that must still fit one line.
        for granted in [false, true] {
            let micStep = VStack(spacing: VeloraSpacing.xl) {
                PermissionCard(
                    symbol: "mic.fill",
                    title: L10n.text("Microphone"),
                    explanation: L10n.text(
                        "Velora turns your voice into text on this Mac. The audio goes nowhere else."),
                    granted: granted,
                    buttonTitle: granted ? L10n.text("Granted") : L10n.text("Allow Access"),
                    action: {})
                OnboardingMicCheckCard(granted: granted)
            }
            .padding(.horizontal, 24)  // OnboardingLayout.sideMargin, private to its view
            .frame(width: 640, height: 520)
            .background(VeloraPanel.canvas.ignoresSafeArea())
            let micWindow = shellWindow(root: micStep, size: NSSize(width: 640, height: 520))
            writeShell(
                micWindow,
                name: granted ? "onboarding-microphone-ready" : "onboarding-microphone",
                into: dir)
        }

        // Full-height card panes, seeded so the charts render with real
        // shapes (the windowed pane snapshots above cut below the fold and
        // draw from the live — possibly empty — history).
        renderSeededStats(model: model, into: dir)
        renderExpandedHistory(model: model, history: history, into: dir)
        SettingsSnapshots.render(model: model, into: dir)
    }

    /// Shows the repo's `VERSION` wherever the app prints its version, as the
    /// bundled app does (see `VeloraAppInfo.versionOverride`). Shared with
    /// `--window-snapshot`.
    @MainActor
    static func useRepoVersion() {
        guard let root = ResourceLocator.repoRoot,
              let text = try? String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
        else { return }
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !version.isEmpty { VeloraAppInfo.versionOverride = version }
    }

    /// The History journal with its newest entry expanded
    /// (`main-history-expanded.png`): the raised card, the "As heard"
    /// disclosure and the action capsules never show in the pane snapshot,
    /// which draws every row collapsed. Skipped when the store is empty.
    @MainActor
    private static func renderExpandedHistory(
        model: SettingsModel, history: HistoryStore, into dir: URL
    ) {
        let viewModel = HistoryViewModel(history: history, supervisor: nil)
        guard let newest = viewModel.records.first else { return }
        let view = NSHostingView(
            rootView: HistorySettingsView(model: model, viewModel: viewModel)
                .padding(VeloraSpacing.l)
                .background(VeloraPanel.canvas))
        view.frame = NSRect(origin: .zero, size: NSSize(width: 840, height: 560))
        // `onAppear` fires on the first layout and reloads (collapsing
        // everything), so lay out first and expand after it ran.
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        viewModel.expandedID = newest.id
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        view.layoutSubtreeIfNeeded()
        write(view: view, to: dir.appendingPathComponent("main-history-expanded.png"))
    }

    /// A window mirroring the production shell (`applyShellChrome`) — a
    /// default window would hide layout regressions the custom chrome can
    /// introduce. `.fullSizeContentView` is on so the traffic-light clearance
    /// at the top of the sidebar is exercised. One deliberate exception:
    /// `titlebarAppearsTransparent` stays OFF — it switches the window to
    /// backdrop-material compositing, which offscreen cacheDisplay renders as
    /// an all-white detail column (bisected).
    @MainActor
    private static func shellWindow<Root: View>(root: Root, size: NSSize) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.toolbar = NSToolbar(identifier: "VeloraShellSnapshot")
        window.toolbarStyle = .unified
        window.backgroundColor = VeloraPanel.canvasColor
        window.setContentSize(size)
        return window
    }

    /// Gives SwiftUI a few runloop turns to swap the detail pane and run its
    /// async onAppear loads before drawing the content view.
    @MainActor
    private static func writeShell(_ window: NSWindow, name: String, into dir: URL) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        guard let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        write(view: content, to: dir.appendingPathComponent("\(name).png"))
    }

    /// Scrolls every scroller under `view` to its end. Twice, with a
    /// runloop turn between, because a lazy stack grows its height as the
    /// rows near the end are built.
    @MainActor
    static func scrollToEnd(in view: NSView?) {
        guard let view else {
            return
        }
        for _ in 0..<2 {
            for scroller in scrollViews(in: view) {
                guard let document = scroller.documentView else {
                    continue
                }
                let clip = scroller.contentView
                let overflow = max(0, document.frame.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: 0, y: document.isFlipped ? overflow : 0))
                scroller.reflectScrolledClipView(clip)
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        }
    }

    @MainActor
    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// The whole Stats pane over a deterministic 12-week fixture history,
    /// tall enough that nothing scrolls, for each range
    /// (`stats-pane-<range>.png`): headline, tiles, every chart and the
    /// share section on one page. Then the share card itself exactly as
    /// Copy Image and Save PNG… export it, in both of its themes
    /// (`stats-share-card.png`, `stats-share-card-paper.png`).
    @MainActor
    private static func renderSeededStats(model: SettingsModel, into dir: URL) {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-stats-snapshot-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: fixtureRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let store = HistoryStore(
            url: fixtureRoot.appendingPathComponent("history.sqlite3"),
            removeArchivedClip: { _ in })

        seedFixtureHistory(store)

        // Standalone view, no window: paint the canvas so dark text has a
        // dark page behind it instead of a transparent PNG. Loads run inline
        // (`StatsViewModel.loadsInline`), so the first frame has real numbers.
        let selection = MainWindowSelection()
        let pageSize = NSSize(width: 960, height: 1_560)
        var card: IntelligenceShareCard?
        for range in StatsRange.allCases {
            let vm = StatsViewModel(history: store)
            vm.range = range
            vm.reloadFull()
            if range == .thirtyDays { card = vm.shareCard }
            let view = NSHostingView(
                rootView: StatsPane(model: model, selection: selection, viewModel: vm)
                    .padding(VeloraSpacing.xl)
                    .background(VeloraPanel.canvas))
            snapshot(view, size: pageSize, name: "stats-pane-\(range.rawValue)", dir: dir)
        }
        guard let card else { return }
        for (theme, name) in [(StatsShareTheme.ink, "stats-share-card"), (.paper, "stats-share-card-paper")] {
            guard let png = try? IntelligenceShareCardRenderer.pngData(for: card, theme: theme) else {
                print("snapshot \(name) FAILED: the share card did not render")
                continue
            }
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }

    /// The sidebar footer in each state worth looking at: ready and up to
    /// date, an update waiting, an update downloading, and the engine still
    /// downloading its speech model. The rail's vibrancy doesn't survive
    /// offscreen drawing, so the real footer views draw on the canvas.
    @MainActor
    private static func renderSidebarFooter(model: SettingsModel, into dir: URL) {
        let savedAvailable = model.availableUpdate
        let savedStatus = model.updateCheckStatus
        defer {
            model.availableUpdate = savedAvailable
            model.updateCheckStatus = savedStatus
        }
        func footer(engine: EngineSupervisor?, name: String) {
            let rows = VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                EngineStatusLine(supervisor: engine)
                SidebarUpdateRow(model: model)
            }
            .padding(VeloraSpacing.s)
            .frame(width: 215, alignment: .leading)
            .background(VeloraPanel.canvas)
            snapshot(NSHostingView(rootView: rows), size: NSSize(width: 215, height: 64), name: name, dir: dir)
        }
        let ready = EngineSupervisor()
        ready.simulateState(.ready)
        let starting = EngineSupervisor()
        starting.simulateSpawn(firstBootstrap: true, engineRefreshed: false)
        let broken = EngineSupervisor()
        broken.simulateState(.degraded("uv not found. Install it from https://astral.sh/uv"))

        model.availableUpdate = nil
        model.updateCheckStatus = SettingsModel.statusAfterSuccessfulUpdateCheck(
            availableUpdate: nil, currentVersion: VeloraAppInfo.shortVersion)
        footer(engine: ready, name: "main-footer-ready")
        footer(engine: starting, name: "main-footer-starting")
        footer(engine: broken, name: "main-footer-problem")
        model.updateCheckStatus = SidebarUpdate.checkingStatus
        footer(engine: ready, name: "main-footer-checking")
        model.availableUpdate = UpdateChecker.Update(
            version: "9.9.9", page: URL(string: "https://example.invalid/releases/9.9.9")!,
            notes: "", publishedAt: nil, asset: nil)
        footer(engine: ready, name: "main-footer-update")
    }

    /// History at the window's minimum after a very busy week
    /// (`main-history-min-busy.png`): the stats strip's widest numbers, six
    /// digits of words and hours of time saved, must stay whole on one line.
    @MainActor
    private static func renderBusyHistory(
        model: SettingsModel, meetings: MeetingStore, coordinator: MeetingCoordinator,
        processor: MeetingProcessor, into dir: URL
    ) {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-home-snapshot-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let store = HistoryStore(
            url: fixtureRoot.appendingPathComponent("history.sqlite3"),
            removeArchivedClip: { _ in })

        // 7 days × 60 dictations × 330 words: 138,600 words, 420 dictations.
        let busyDays = 7
        let dictationsPerDay = 60
        let wordsPerDictation = 330
        let text = Array(repeating: "word", count: wordsPerDictation).joined(separator: " ")
        let today = Calendar.current.startOfDay(for: Date())
        for daysAgo in 0..<busyDays {
            let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: today) ?? today
            for slot in 0..<dictationsPerDay {
                store.insert(DictationRecord(
                    timestamp: day.addingTimeInterval(TimeInterval(slot * 60)),
                    bundleID: "com.apple.Notes", appName: "Notes",
                    raw: text, final: text, mode: "Notes",
                    durationMs: wordsPerDictation * 380, cleanupMs: 250))
            }
        }

        let drained = DispatchSemaphore(value: 0)
        store.drain { drained.signal() }
        drained.wait()

        let selection = MainWindowSelection()
        selection.pane = .history
        let root = MainRootView(
            model: model, selection: selection, supervisor: nil,
            history: store, meetings: meetings,
            meetingCoordinator: coordinator, meetingProcessor: processor,
            actions: MainWindowActions(openSetupAssistant: {}))
        let window = shellWindow(root: root, size: NSSize(width: 960, height: 620))
        writeShell(window, name: "main-history-min-busy", into: dir)
    }

    /// Twelve weeks of deterministic dictations across five apps. Shared
    /// with `--window-snapshot` so both harnesses draw the same data.
    @MainActor
    static func seedFixtureHistory(_ store: HistoryStore) {
        let apps: [(name: String, bundle: String, mode: String)] = [
            ("Messages", "com.apple.MobileSMS", "Message"),
            ("Notes", "com.apple.Notes", "Notes"),
            ("Mail", "com.apple.mail", "Email"),
            ("Safari", "com.apple.Safari", "Default"),
            ("Terminal", "com.apple.Terminal", "Terminal"),
        ]
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        for daysAgo in 0..<84 {  // twelve weeks
            // Deterministic gaps + a weekly rhythm so the heatmap shows all
            // four intensity buckets and the bar chart varies visibly.
            if daysAgo % 9 == 3 || daysAgo % 13 == 7 { continue }
            let dictations = 1 + (daysAgo % 3)
            for slot in 0..<dictations {
                let words = 30 + ((daysAgo * 37 + slot * 61) % 320)
                let app = apps[(daysAgo + slot) % apps.count]
                let text = Array(repeating: "word", count: words)
                    .joined(separator: " ")
                // Spread dictations across 8:00 to 19:59 so the weekday by
                // hour heatmap varies; today's rows clamp to before now.
                let hour = 8 + (daysAgo * 5 + slot * 3) % 12
                let day = calendar.date(byAdding: .day, value: -daysAgo, to: today) ?? today
                let spread = day.addingTimeInterval(TimeInterval(hour * 3_600 + slot * 600))
                let timestamp = min(spread, now.addingTimeInterval(TimeInterval(-slot * 600)))
                var record = DictationRecord(
                    timestamp: timestamp,
                    bundleID: app.bundle, appName: app.name,
                    raw: text, final: text, mode: app.mode,
                    durationMs: words * 380,
                    cleanupMs: 250 + (daysAgo % 5) * 40)
                record.cleanupWallMs = 400 + (daysAgo % 5) * 50
                record.finalizationMs = 700 + (daysAgo % 7) * 60
                record.sessionID = "snap-\(daysAgo)-\(slot)"
                record.sttMs = 650 + (daysAgo % 6) * 90
                record.cleanupApplied = daysAgo % 4 != 0
                store.insert(record)
            }
        }
        // Serial write queue: this barrier returns only after every insert
        // above is durable, so the view model's first load sees all rows.
        let drained = DispatchSemaphore(value: 0)
        store.drain { drained.signal() }
        drained.wait()
    }

    /// Words and rules everywhere and in two modes, a rule for a mode that
    /// no longer exists, two learned corrections and two auto-learned words:
    /// every kind of row the Dictionary draws. Shared with `--window-snapshot`.
    @MainActor
    static func seedFixtureDictionary(_ dictionary: DictionaryRepository) {
        for term in ["Velora", "Kubernetes", "Harshi"] {
            _ = try? dictionary.add(writeAs: term)
        }
        _ = try? dictionary.add(writeAs: "Kubectl", heardAs: "cube control")
        _ = try? dictionary.add(writeAs: "Velora", heardAs: "valora")
        for term in ["Rex", "Orca"] {
            _ = try? dictionary.add(writeAs: term, mode: "Agent")
        }
        _ = try? dictionary.add(writeAs: "Claude Code", heardAs: "cloud code", mode: "Agent")
        _ = try? dictionary.add(writeAs: "Slack", heardAs: "slack app", mode: "Message")
        _ = try? dictionary.add(writeAs: "Terraform", heardAs: "terra form", mode: "Legacy shell")
        let date = Date()
        let learned = [
            try? DictionaryEntry.learned(
                wrong: "social kumar", right: "Sushil Kumar", soft: false, deviceID: "fixture", at: date),
            try? DictionaryEntry.learned(
                wrong: "lung", right: "Airlearn", soft: true, deviceID: "fixture", at: date),
            try? DictionaryEntry.automatic(term: "Anviti", banned: false, deviceID: "fixture", at: date),
            try? DictionaryEntry.automatic(term: "Hermes", banned: false, deviceID: "fixture", at: date),
        ].compactMap { $0 }
        try? dictionary.mergeRemote(DictionaryDocument(entries: learned))
    }

    /// The Dictionary pane in each state worth looking at: every kind of row
    /// with a live test result, one mode's scope, a quiet engine-not-ready
    /// tester, Snippets, and the entry sheet for a new and an existing entry.
    @MainActor
    private static func renderDictionary(into dir: URL) {
        let dictionary = DictionaryRepository(deviceID: "snapshot-dictionary")
        seedFixtureDictionary(dictionary)
        let snippets = SnippetStore()
        for (trigger, text) in [
            ("my signature", "Sushil Kumar\nFounder, Velora"),
            ("booking link", "You can book a time at https://cal.example.com/sushil"),
        ] { try? snippets.save(trigger: trigger, text: text) }
        let model = SettingsModel(
            supervisor: nil, dictionary: dictionary,
            dictionarySync: ICloudDictionarySync(repository: dictionary))
        let scopes = DictionaryScopes(modes: Mode.loadAll(from: AppConfig.modesDirectory))

        func tester(ready: Bool, text: String, mode: String?) -> DictionaryTester {
            let canned: [String: Any] = [
                "before": "open cloud code in valora and ask rex to run the terra form plan",
                "after": mode == "Agent"
                    ? "open Claude Code in Velora and ask Rex to run the terra form plan"
                    : "open cloud code in Velora and ask rex to run the terra form plan",
                "rules": (mode == "Agent"
                    ? [["heard": "cloud code", "written": "Claude Code", "scope": "agent"]] : [])
                    + [["heard": "valora", "written": "Velora", "scope": "global"]],
            ]
            let tester = DictionaryTester(ask: { _, _, done in
                done(ready ? canned : nil)
                return nil
            })
            tester.mode = mode
            tester.text = text
            tester.send()
            return tester
        }
        func pane<Content: View>(_ content: Content, status: DictionarySyncStatus, name: String,
                                 size: NSSize = NSSize(width: 900, height: 1040), padded: Bool = true) {
            model.dictionarySyncStatus = status
            let view = content
                .padding(.horizontal, padded ? 24 : 0).padding(.vertical, padded ? 16 : 0)
                .frame(width: size.width, height: size.height)
                .background(VeloraPanel.canvas)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.setContentSize(size)
            writeShell(window, name: name, into: dir)
        }
        let sentence = "open cloud code in valora and ask rex to run the terra form plan"
        pane(DictionarySettingsView(model: model, tester: tester(ready: true, text: sentence, mode: "Agent")),
             status: .synced, name: "dictionary-words", size: NSSize(width: 900, height: 1300))
        pane(DictionarySettingsView(
                model: model, tester: tester(ready: true, text: sentence, mode: "Agent"),
                filter: .mode("agent")),
             status: .syncing, name: "dictionary-agent-scope")
        pane(DictionarySettingsView(
                model: model, tester: tester(ready: false, text: sentence, mode: nil), filter: .everywhere),
             status: .error("iCloud Drive could not sync the dictionary. Try again."),
             name: "dictionary-quiet-tester", size: NSSize(width: 900, height: 900))
        pane(DictionarySettingsView(model: model, section: .snippets),
             status: .localOnly, name: "dictionary-snippets", size: NSSize(width: 900, height: 420))
        pane(DictionaryEditorSheet(
                model: model, editing: nil, scopes: scopes,
                defaultScope: scopes.item(forKey: "agent"), onSave: { _ in }),
             status: .synced, name: "dictionary-editor-add", size: NSSize(width: 440, height: 320), padded: false)
        pane(DictionaryEditorSheet(
                model: model, editing: model.dictionaryRows.first { $0.mode == "Legacy shell" },
                scopes: scopes, defaultScope: nil, onSave: { _ in }),
             status: .synced, name: "dictionary-editor-removed-mode", size: NSSize(width: 440, height: 320), padded: false)
    }

    /// One finished "Product review" meeting with notes and two speakers.
    /// Shared with `--window-snapshot`. Returns the meeting's id.
    @MainActor
    @discardableResult
    static func seedFixtureMeeting(_ store: MeetingStore) -> String {
        let id = UUID().uuidString
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        store.insertProcessing(MeetingRecord(
            id: id, title: "Product review", startedAt: started,
            endedAt: started.addingTimeInterval(2_400), sourceApp: "Slack Huddle",
            status: .processing))
        store.appendSegment(MeetingSegment(
            meetingID: id, speaker: .me, chunkIndex: 0,
            startMs: 0, endMs: 30_000,
            text: "I will prepare the implementation plan."))
        store.appendSegment(MeetingSegment(
            meetingID: id, speaker: .them, chunkIndex: 0,
            startMs: 2_000, endMs: 32_000,
            text: "Please include the acceptance criteria."))
        store.complete(meetingID: id, notes: MeetingNotes(
            summary: "The review aligned on a focused implementation plan and clear acceptance criteria.",
            decisions: ["Keep the experience local and single-player"],
            actionItems: ["Me: prepare the implementation plan"]))
        return id
    }

    @MainActor
    private static func renderMeetingNotes(
        into dir: URL, completion: @escaping () -> Void
    ) {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-meeting-snapshot-\(UUID().uuidString)", isDirectory: true)
        let store = MeetingStore(
            url: fixtureRoot.appendingPathComponent("meetings.sqlite3"),
            filesRoot: fixtureRoot)
        let id = seedFixtureMeeting(store)

        let model = MeetingNotesWindowModel(store: store)
        model.show(meetingID: id)
        let deadline = Date().addingTimeInterval(2)
        func renderWhenLoaded() {
            guard model.record != nil || Date() >= deadline else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                    renderWhenLoaded()
                }
                return
            }
            let view = NSHostingView(rootView: MeetingNotesWindowView(model: model))
            snapshot(
                view, size: NSSize(width: 760, height: 680),
                name: "meeting-notes-focused", dir: dir)
            try? FileManager.default.removeItem(at: fixtureRoot)
            completion()
        }
        renderWhenLoaded()
    }

    // MARK: - Rendering

    @MainActor
    private static func snapshot(
        _ view: NSView, size: NSSize, name: String, dir: URL, settle: TimeInterval = 0.3
    ) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .windowBackgroundColor
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        RunLoop.current.run(until: Date(timeIntervalSinceNow: settle))
        view.layoutSubtreeIfNeeded()
        write(view: view, to: dir.appendingPathComponent("\(name).png"))
    }

    @MainActor
    private static func write(view: NSView, to url: URL) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            NSLog("Velora: snapshot failed for %@ (no bitmap rep)", url.lastPathComponent)
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
        NSLog("Velora: snapshot wrote %@", url.path)
    }
}

/// Switches the sidebar's keyboard-focus look on for a snapshot window,
/// which is never key and so can't show it for real.
final class SidebarFocusSwitch: ObservableObject {
    @Published var focus: SidebarFocus?
}

struct SidebarFocusSwitched<Content: View>: View {
    @ObservedObject var state: SidebarFocusSwitch
    let content: Content

    var body: some View {
        content.environment(\.sidebarFocusOverride, state.focus)
    }
}
#endif
