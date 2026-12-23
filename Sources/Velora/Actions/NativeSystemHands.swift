import AppKit
import ApplicationServices
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// Fast, direct native macOS execution hands for Action Mode.
///
/// Replaces slow multi-turn GUI clicking through System Settings, window
/// chrome, or media players with sub-50ms native macOS APIs (IOKit, AppKit,
/// CoreGraphics, Accessibility, and Standard Additions).
enum NativeSystemHands {
    // NX_KEYTYPE constants from IOKit/hidsystem/ev_keymap.h
    private static let nxKeyBrightnessUp: Int32 = 2
    private static let nxKeyBrightnessDown: Int32 = 3
    private static let nxKeyPlay: Int32 = 16
    private static let nxKeyNext: Int32 = 17
    private static let nxKeyPrevious: Int32 = 18

    private static let awakeLock = NSLock()
    private static var awakeAssertionID: IOPMAssertionID = 0
    private static var isKeepingAwake = false

    // MARK: - System Control

    static func systemControl(action: String, value: String?) -> (ok: Bool, detail: String) {
        switch action.lowercased() {
        case "volume_up":
            let step = clampVolumeDelta(value)
            let ok = runAppleScript(
                "set v to output volume of (get volume settings)\n"
                + "set volume output volume (v + \(step))")
            return (ok, ok ? "volume up" : "volume adjustment failed")

        case "volume_down":
            let step = clampVolumeDelta(value)
            let ok = runAppleScript(
                "set v to output volume of (get volume settings)\n"
                + "set volume output volume (v - \(step))")
            return (ok, ok ? "volume down" : "volume adjustment failed")

        case "volume_mute":
            let ok = runAppleScript("set volume with output muted")
            return (ok, ok ? "muted" : "mute failed")

        case "volume_unmute":
            let ok = runAppleScript("set volume without output muted")
            return (ok, ok ? "unmuted" : "unmute failed")

        case "volume_set":
            guard let raw = value.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
                  (0...100).contains(raw) else {
                return (false, "volume must be between 0 and 100")
            }
            let ok = runAppleScript("set volume output volume \(raw)")
            return (ok, ok ? "volume set to \(raw)%" : "setting volume failed")

        case "brightness_up":
            let steps = max(1, min(8, value.flatMap { Int($0) } ?? 2))
            for _ in 0..<steps { postSystemDefinedKey(nxKeyBrightnessUp) }
            return (true, "brightness up")

        case "brightness_down":
            let steps = max(1, min(8, value.flatMap { Int($0) } ?? 2))
            for _ in 0..<steps { postSystemDefinedKey(nxKeyBrightnessDown) }
            return (true, "brightness down")

        case "dark_mode_on":
            let ok = runAppleScript(
                "tell application \"System Events\" to tell appearance preferences to set dark mode to true")
            return (ok, ok ? "dark mode on" : "could not enable dark mode")

        case "dark_mode_off":
            let ok = runAppleScript(
                "tell application \"System Events\" to tell appearance preferences to set dark mode to false")
            return (ok, ok ? "dark mode off" : "could not disable dark mode")

        case "dark_mode_toggle":
            let ok = runAppleScript(
                "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
            return (ok, ok ? "toggled dark mode" : "could not toggle dark mode")

        case "stay_awake_on":
            let ok = setStayAwake(true)
            return (ok, ok ? "keeping screen awake" : "could not prevent display sleep")

        case "stay_awake_off":
            let ok = setStayAwake(false)
            return (ok, ok ? "screen sleep restored" : "could not release sleep assertion")

        case "stay_awake_toggle":
            let next = !stayAwakeActive
            let ok = setStayAwake(next)
            return (ok, next ? "keeping screen awake" : "screen sleep restored")

        case "lock_screen":
            guard let qCode = ActionKey.keyCode(for: "q"),
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: qCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: qCode, keyDown: false)
            else { return (false, "could not synthesize lock shortcut") }
            let flags: CGEventFlags = [.maskControl, .maskCommand]
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return (true, "screen locked")

        case "media_play_pause":
            return controlUniversalMedia(.playPause)

        case "media_play":
            return controlUniversalMedia(.play)

        case "media_pause":
            return controlUniversalMedia(.pause)

        case "media_next":
            return controlUniversalMedia(.next)

        case "media_previous":
            return controlUniversalMedia(.previous)

        case "open_path":
            guard let path = resolvedPath(value) else {
                return (false, "path does not exist")
            }
            let ok = onMain { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            return (ok, ok ? "opened \(URL(fileURLWithPath: path).lastPathComponent)" : "could not open path")

        case "reveal_path":
            guard let path = resolvedPath(value) else {
                return (false, "path does not exist")
            }
            onMain {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
            return (true, "revealed \(URL(fileURLWithPath: path).lastPathComponent)")

        case "notify":
            let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return (false, "empty notification text") }
            let escaped = appleScriptLiteral(String(text.prefix(240)))
            let ok = runAppleScript("display notification \(escaped) with title \"Velora\"")
            return (ok, ok ? "notification sent" : "notification failed")

        default:
            return (false, "unsupported system control '\(action)'")
        }
    }

    // MARK: - Window Control

    static func windowControl(action: String, target: String?) -> (ok: Bool, detail: String) {
        if action.lowercased() == "list" {
            return listOpenWindows(filtering: target)
        }
        guard Permissions.accessibilityGranted else {
            return (false, "Accessibility permission is required")
        }
        let app: NSRunningApplication?
        if let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            app = resolveRunningApp(named: target)
        } else {
            app = onMain { NSWorkspace.shared.frontmostApplication }
        }
        guard let app, app.processIdentifier > 0 else {
            return (false, "target app is not running")
        }
        let appName = app.localizedName ?? "Window"
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)

        if action == "focus" {
            _ = AXUIElementSetAttributeValue(
                appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            onMain {
                NSApp.yieldActivation(to: app)
                app.activate(options: [.activateAllWindows])
            }
            if let window = primaryAXWindow(of: appElement) {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            }
            return (true, "focused \(appName)")
        }

        guard let window = primaryAXWindow(of: appElement) else {
            return (false, "no window found for \(appName)")
        }

        switch action {
        case "minimize":
            let err = AXUIElementSetAttributeValue(
                window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return (err == .success, err == .success ? "minimized \(appName)" : "could not minimize \(appName)")

        case "close":
            var closeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                window, kAXCloseButtonAttribute as CFString, &closeRef) == .success,
                let closeRef, CFGetTypeID(closeRef) == AXUIElementGetTypeID()
            else {
                return (false, "no close button on \(appName)")
            }
            let closeButton = closeRef as! AXUIElement
            let err = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
            return (err == .success, err == .success ? "closed \(appName) window" : "could not close \(appName) window")

        case "tile_left", "tile_right", "tile_maximize", "tile_center":
            guard let frame = targetTileFrame(for: action, window: window) else {
                return (false, "could not compute display bounds")
            }
            var origin = CGPoint(x: frame.origin.x, y: frame.origin.y)
            var size = CGSize(width: frame.size.width, height: frame.size.height)
            guard let posVal = AXValueCreate(.cgPoint, &origin),
                  let sizeVal = AXValueCreate(.cgSize, &size) else {
                return (false, "could not build window geometry")
            }
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
            let sizeErr = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
            // Re-apply position once after resize in case macOS clamped pre-resize.
            let posErr = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
            let ok = sizeErr == .success || posErr == .success
            return (ok, ok ? "\(action.replacingOccurrences(of: "_", with: " ")) \(appName)" : "window resize not supported by \(appName)")

        default:
            return (false, "unsupported window action '\(action)'")
        }
    }

    // MARK: - Scroll

    static func scroll(direction: String, amount: Int) -> Bool {
        let lines = Int32(max(1, min(30, amount)))
        let dy: Int32
        let dx: Int32
        switch direction.lowercased() {
        case "down": (dy, dx) = (-lines, 0)
        case "up": (dy, dx) = (lines, 0)
        case "left": (dy, dx) = (0, lines)
        case "right": (dy, dx) = (0, -lines)
        default: return false
        }
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0) else { return false }
        event.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }

    // MARK: - Clipboard

    static func clipboard(action: String, text: String?) -> (ok: Bool, detail: String) {
        switch action.lowercased() {
        case "write":
            guard let text, !text.isEmpty else { return (false, "missing clipboard text") }
            onMain {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return (true, "copied \(text.count) chars to clipboard")
        case "read":
            let (content, secret): (String, Bool) = onMain {
                let pb = NSPasteboard.general
                let types = Set((pb.types ?? []).map(\.rawValue))
                return (pb.string(forType: .string) ?? "",
                        !types.isDisjoint(with: ["org.nspasteboard.ConcealedType", "com.agilebits.onepassword"]))
            }
            // A password manager marks what it copies.
            if secret { return (false, "the clipboard holds a password") }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, trimmed.isEmpty ? "Clipboard is empty" : trimmed)
        default:
            return (false, "unsupported clipboard action '\(action)'")
        }
    }

    // MARK: - System Info (Instant Live Answers)

    static func systemInfo(what: String) -> String {
        switch what.lowercased() {
        case "battery":
            return batterySummary()
        case "time":
            let formatter = DateFormatter()
            formatter.dateFormat = "h:mm a, EEE MMM d"
            return formatter.string(from: Date())
        case "disk":
            return diskSummary()
        case "memory":
            return memorySummary()
        case "volume":
            if let out = runAppleScriptOutput(
                "set s to get volume settings\n"
                + "if output muted of s then\nreturn \"Muted (\" & (output volume of s) & \"%)\"\n"
                + "else\nreturn \"Volume: \" & (output volume of s) & \"%\"\nend if") {
                return out
            }
            return "Volume unavailable"
        case "now_playing":
            return nowPlayingSummary()
        case "cpu":
            return cpuSummary()
        case "network":
            return networkSummary()
        case "profile":
            return SystemProfile.current().humanSummary
        default:
            return "Unknown info query '\(what)'"
        }
    }

    // MARK: - Browser Tab Control (Safari + Chromium)

    private static let cachedDefaultBrowser: String = {
        guard let https = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: https) else {
            return ""
        }
        return appURL.deletingPathExtension().lastPathComponent
    }()

    static var defaultBrowserName: String { cachedDefaultBrowser }

    private static let chromiumBrowsers: [String: String] = [
        "com.google.chrome": "Google Chrome",
        "com.brave.browser": "Brave Browser",
        "company.thebrowser.browser": "Arc",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.vivaldi.vivaldi": "Vivaldi",
    ]

    static func browserControl(
        action: String, target: String?, browser: String?
    ) -> (ok: Bool, detail: String, answer: String?) {
        let resolved = resolveBrowser(named: browser)
        let appName = resolved.name
        let isSafari = resolved.isSafari

        switch action.lowercased() {
        case "new_tab":
            let urlLit = target.map { appleScriptLiteral($0) }
            if isSafari {
                let script = urlLit.map {
                    "tell application \"Safari\" to tell front window to set current tab to (make new tab with properties {URL:\($0)})"
                } ?? "tell application \"Safari\" to tell front window to set current tab to (make new tab)"
                if runAppleScript(script) { return (true, "opened new Safari tab", nil) }
            } else if !appName.isEmpty {
                let script = urlLit.map {
                    "tell application \(appleScriptLiteral(appName)) to tell front window to make new tab with properties {URL:\($0)}"
                } ?? "tell application \(appleScriptLiteral(appName)) to tell front window to make new tab"
                if runAppleScript(script) { return (true, "opened new \(appName) tab", nil) }
            }
            return browserShortcut("t", .maskCommand, in: appName, "opened new tab")

        case "close_tab":
            if isSafari {
                if runAppleScript("tell application \"Safari\" to close current tab of front window") {
                    return (true, "closed Safari tab", nil)
                }
            } else if !appName.isEmpty {
                if runAppleScript("tell application \(appleScriptLiteral(appName)) to close active tab of front window") {
                    return (true, "closed \(appName) tab", nil)
                }
            }
            return browserShortcut("w", .maskCommand, in: appName, "closed tab")

        case "next_tab":
            return browserShortcut("tab", .maskControl, in: appName, "next tab")

        case "previous_tab":
            return browserShortcut("tab", [.maskControl, .maskShift], in: appName, "previous tab")

        case "back", "forward":
            let back = action.lowercased() == "back"
            if !isSafari, runAppleScript("tell application \(appleScriptLiteral(appName)) to go \(back ? "back" : "forward") active tab of front window") {
                return (true, back ? "went back" : "went forward", nil)
            }
            return browserShortcut(back ? "left_bracket" : "right_bracket", .maskCommand, in: appName,
                                   back ? "went back" : "went forward")

        case "reload":
            if isSafari {
                if runAppleScript("tell application \"Safari\" to do JavaScript \"location.reload()\" in current tab of front window") {
                    return (true, "reloaded Safari tab", nil)
                }
            } else if !appName.isEmpty {
                if runAppleScript("tell application \(appleScriptLiteral(appName)) to reload active tab of front window") {
                    return (true, "reloaded \(appName) tab", nil)
                }
            }
            return browserShortcut("r", .maskCommand, in: appName, "reloaded tab")

        case "list_tabs":
            guard !appName.isEmpty else { return (false, "no supported browser running", nil) }
            let script: String
            if isSafari {
                script = """
                tell application "Safari"
                    set out to ""
                    repeat with w in windows
                        repeat with t in tabs of w
                            set out to out & (name of t) & " (" & (URL of t) & ")" & linefeed
                        end repeat
                    end repeat
                    return out
                end tell
                """
            } else {
                script = """
                tell application \(appleScriptLiteral(appName))
                    set out to ""
                    repeat with w in windows
                        repeat with t in tabs of w
                            set out to out & (title of t) & " (" & (URL of t) & ")" & linefeed
                        end repeat
                    end repeat
                    return out
                end tell
                """
            }
            guard let raw = runAppleScriptOutput(script) else {
                return (false, "could not read tabs from \(appName)", nil)
            }
            let titles = raw.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if titles.isEmpty { return (true, "no open tabs", "No open tabs in \(appName)") }
            return (true, "listed \(titles.count) tabs", titles.prefix(80).joined(separator: "\n"))

        case "switch_tab":
            guard let query = target?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty, !appName.isEmpty else {
                return (false, "missing tab query or running browser", nil)
            }
            let qLit = appleScriptLiteral(query.lowercased())
            let script: String
            if isSafari {
                script = """
                tell application "Safari"
                    repeat with w in windows
                        repeat with i from 1 to count of tabs of w
                            set t to tab i of w
                            set combined to ((name of t) & " " & (URL of t))
                            ignoring case
                                if combined contains \(qLit) then
                                    set current tab of w to t
                                    set index of w to 1
                                    activate
                                    return name of t
                                end if
                            end ignoring
                        end repeat
                    end repeat
                    return ""
                end tell
                """
            } else {
                script = """
                tell application \(appleScriptLiteral(appName))
                    repeat with w in windows
                        repeat with i from 1 to count of tabs of w
                            set t to tab i of w
                            set combined to ((title of t) & " " & (URL of t))
                            ignoring case
                                if combined contains \(qLit) then
                                    set active tab index of w to i
                                    set index of w to 1
                                    activate
                                    return title of t
                                end if
                            end ignoring
                        end repeat
                    end repeat
                    return ""
                end tell
                """
            }
            if let matched = runAppleScriptOutput(script), !matched.isEmpty {
                return (true, "switched to tab \"\(matched)\"", nil)
            }
            return (false, "no open tab matching \"\(query)\" in \(appName)", nil)

        case "read_page":
            return readActiveBrowserPage(appName: appName, isSafari: isSafari)

        case "bookmarks":
            return searchBrowserBookmarks(query: target)

        case "recent_downloads":
            return recentDownloadsSummary(filter: target)

        default:
            return (false, "unsupported browser action '\(action)'", nil)
        }
    }

    // MARK: - Spotlight File Search (`mdfind`)

    static func findFiles(
        query: String, directory: String?
    ) -> (ok: Bool, detail: String, answer: String?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "empty search query", nil) }
        var args: [String] = []
        if let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                args.append(contentsOf: ["-onlyin", expanded])
            }
        }
        // Prefer filename match first, fall back to general Spotlight query.
        args.append("-name")
        args.append(trimmed)
        let run = runSubprocess(executable: "/usr/bin/mdfind", arguments: args, cwd: nil, timeoutSeconds: 8)
        var lines = run.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if lines.isEmpty {
            var broadArgs: [String] = []
            if let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                let expanded = (dir as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    broadArgs.append(contentsOf: ["-onlyin", expanded])
                }
            }
            broadArgs.append(trimmed)
            let broad = runSubprocess(executable: "/usr/bin/mdfind", arguments: broadArgs, cwd: nil, timeoutSeconds: 8)
            lines = broad.output
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if lines.isEmpty {
            return (true, "no files matched", "No files found matching \"\(trimmed)\"")
        }
        let shown = lines.prefix(20).map { ($0 as NSString).abbreviatingWithTildeInPath }
        return (true, "found \(lines.count) files", shown.joined(separator: "\n"))
    }

    // MARK: - Shell (Opt-In)

    static func runShellCommand(
        command: String, cwd: String?, isCancelled: @escaping () -> Bool = { false }
    ) -> (ok: Bool, detail: String, answer: String?) {
        let folder = cwd.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        guard FileManager.default.fileExists(atPath: folder) else {
            return (false, "there is no folder \(folder)", nil)
        }
        let run = runSubprocess(
            executable: "/bin/zsh", arguments: ["-lc", command], cwd: folder,
            timeoutSeconds: shellTimeoutSeconds, isCancelled: isCancelled)
        let output = run.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if run.timedOut { return (false, "it was still running after \(shellTimeoutSeconds) seconds", nil) }
        // A failing test run is an answer, not a broken step.
        let status = run.exitCode == 0 ? "" : "exit code \(run.exitCode)\n"
        return (true, status.isEmpty ? "ran" : "exit code \(run.exitCode)",
                status + (output.isEmpty ? "(no output)" : output))
    }

    /// A test suite needs longer than a lookup; Esc stops it at any time.
    private static let shellTimeoutSeconds = 120

    // MARK: - Coding Agent Orchestration (Opt-In)

    static func codingAgent(
        action: String, agent: String?, path: String?, prompt: String?
    ) -> (ok: Bool, detail: String, answer: String?) {
        let profile = SystemProfile.current()
        let chosenAgent: String = {
            if let req = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !req.isEmpty, req != "auto" {
                return req
            }
            return profile.codingAgents.first ?? "claude"
        }()

        switch action.lowercased() {
        case "list":
            var parts: [String] = []
            if profile.codingAgents.isEmpty {
                parts.append("Installed agents: none detected")
            } else {
                parts.append("Agents: \(profile.codingAgents.joined(separator: ", "))")
            }
            if let tmuxPath = SystemProfile.findExecutable("tmux") {
                let sessions = runSubprocess(
                    executable: tmuxPath,
                    arguments: ["list-sessions", "-F", "#{session_name}:#{pane_current_command}"],
                    cwd: nil, timeoutSeconds: 4)
                let list = sessions.output
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if !list.isEmpty {
                    parts.append("tmux: \(list.prefix(6).joined(separator: ", "))")
                }
            }
            let summary = parts.joined(separator: " · ")
            return (true, summary, summary)

        case "read":
            guard let tmuxPath = SystemProfile.findExecutable("tmux") else {
                return (false, "tmux is required to read live agent panes", nil)
            }
            let targetSession = resolveTmuxTarget(tmuxPath: tmuxPath, hint: agent ?? path)
            guard let targetSession else {
                return (false, "no active tmux session found", nil)
            }
            let cap = runSubprocess(
                executable: tmuxPath,
                arguments: ["capture-pane", "-pt", targetSession, "-S", "-30"],
                cwd: nil, timeoutSeconds: 5)
            let lines = cap.output.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return (true, "read \(targetSession)", lines.isEmpty
                ? "\(targetSession) has no output" : "\(targetSession):\n" + lines.joined(separator: "\n"))

        case "prompt":
            guard let msg = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty else {
                return (false, "missing prompt for coding agent", nil)
            }
            if let tmuxPath = SystemProfile.findExecutable("tmux"),
               let targetSession = resolveTmuxTarget(tmuxPath: tmuxPath, hint: agent ?? path ?? chosenAgent),
               runsAgent(tmuxPath: tmuxPath, session: targetSession) {
                let sent = runSubprocess(
                    executable: tmuxPath,
                    arguments: ["send-keys", "-t", targetSession, "-l", msg],
                    cwd: nil, timeoutSeconds: 4)
                _ = runSubprocess(
                    executable: tmuxPath,
                    arguments: ["send-keys", "-t", targetSession, "Enter"],
                    cwd: nil, timeoutSeconds: 4)
                if sent.exitCode == 0 {
                    return (true, "sent prompt to tmux \(targetSession)", "Sent to \(targetSession)")
                }
            }
            // Fall back to one-shot non-interactive CLI run if the requested agent is installed.
            guard let bin = SystemProfile.findExecutable(chosenAgent) else {
                return (false, "coding agent '\(chosenAgent)' is not installed", nil)
            }
            let args: [String]
            switch chosenAgent {
            case "claude": args = ["-p", msg]
            case "codex": args = ["exec", msg]
            case "pi": args = ["-p", msg]
            default: args = [msg]
            }
            let expandedCwd = path.map { ($0 as NSString).expandingTildeInPath }
            let res = runSubprocess(executable: bin, arguments: args, cwd: expandedCwd, timeoutSeconds: 30)
            let out = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.timedOut { return (false, "\(chosenAgent) timed out after 30s", nil) }
            if res.exitCode != 0 {
                return (false, out.isEmpty ? "\(chosenAgent) exited with \(res.exitCode)" : String(out.prefix(220)), nil)
            }
            let summary = out.isEmpty ? "\(chosenAgent) finished" : String(out.prefix(240))
            return (true, summary, summary)

        case "start":
            guard let bin = SystemProfile.findExecutable(chosenAgent) else {
                return (false, "coding agent '\(chosenAgent)' is not installed", nil)
            }
            let dir = path.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
            guard FileManager.default.fileExists(atPath: dir) else {
                return (false, "directory not found: \(dir)", nil)
            }
            if let tmuxPath = SystemProfile.findExecutable("tmux") {
                let baseName = URL(fileURLWithPath: dir).lastPathComponent
                    .replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "-", options: .regularExpression)
                let sessionName = "\(chosenAgent)-\(baseName.isEmpty ? "work" : baseName)"
                var launchCmd = bin
                if let msg = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                    let escaped = msg.replacingOccurrences(of: "'", with: "'\\''")
                    launchCmd += " '\(escaped)'"
                }
                let res = runSubprocess(
                    executable: tmuxPath,
                    arguments: ["new-session", "-d", "-s", sessionName, "-c", dir, launchCmd],
                    cwd: dir, timeoutSeconds: 5)
                if res.exitCode == 0 {
                    return (true, "started \(chosenAgent) in tmux \(sessionName)", "Started \(chosenAgent) in tmux session \(sessionName)")
                }
            }
            // Fallback: open the preferred terminal at the project directory.
            let terminal = profile.defaultTerminal
            let openRes = runSubprocess(
                executable: "/usr/bin/open",
                arguments: ["-a", terminal, dir],
                cwd: nil, timeoutSeconds: 5)
            return (openRes.exitCode == 0,
                    openRes.exitCode == 0 ? "opened \(terminal) at \(dir)" : "could not open \(terminal)",
                    openRes.exitCode == 0 ? "Opened \(terminal) at \(dir)" : nil)

        default:
            return (false, "unsupported coding_agent action '\(action)'", nil)
        }
    }

    private static func resolveBrowser(named requested: String?) -> (name: String, isSafari: Bool) {
        if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
            let lower = req.lowercased()
            if lower.contains("safari") { return ("Safari", true) }
            for (_, name) in chromiumBrowsers where name.lowercased().contains(lower) {
                return (name, false)
            }
            return (req, false)
        }
        let front = onMain { NSWorkspace.shared.frontmostApplication }
        if let bid = front?.bundleIdentifier?.lowercased() {
            if bid == "com.apple.safari" { return ("Safari", true) }
            if let name = chromiumBrowsers[bid] { return (name, false) }
        }
        let def = defaultBrowserName
        if def.lowercased() == "safari" { return ("Safari", true) }
        if !def.isEmpty { return (def, false) }
        return ("Safari", true)
    }

    private static func sendShortcut(_ key: String, flags: CGEventFlags) -> Bool {
        guard let code = ActionKey.keyCode(for: key),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }

    // MARK: - Helpers

    private enum UniversalMediaAction { case playPause, play, pause, next, previous }

    private static func controlUniversalMedia(_ action: UniversalMediaAction) -> (ok: Bool, detail: String) {
        let running = Set(onMain {
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() }
        })
        let front = onMain { NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() }

        // Prefer explicit player AppleScript if Spotify or Apple Music is frontmost or uniquely active.
        if front == "com.spotify.client" || (running.contains("com.spotify.client") && !running.contains("com.apple.music")) {
            let cmd: String
            switch action {
            case .playPause: cmd = "playpause"
            case .play: cmd = "play"
            case .pause: cmd = "pause"
            case .next: cmd = "next track"
            case .previous: cmd = "previous track"
            }
            if runAppleScript("tell application \"Spotify\" to \(cmd)") {
                return (true, "Spotify \(cmd)")
            }
        }
        if front == "com.apple.music" || (running.contains("com.apple.music") && !running.contains("com.spotify.client")) {
            let cmd: String
            switch action {
            case .playPause: cmd = "playpause"
            case .play: cmd = "play"
            case .pause: cmd = "pause"
            case .next: cmd = "next track"
            case .previous: cmd = "previous track"
            }
            if runAppleScript("tell application \"Music\" to \(cmd)") {
                return (true, "Music \(cmd)")
            }
        }

        // Universal macOS system media key (works with YouTube, Chrome, Arc, VLC, Podcasts, Music, Spotify).
        switch action {
        case .playPause, .play, .pause:
            postSystemDefinedKey(nxKeyPlay)
            return (true, action == .pause ? "paused media" : "toggled media playback")
        case .next:
            postSystemDefinedKey(nxKeyNext)
            return (true, "next track")
        case .previous:
            postSystemDefinedKey(nxKeyPrevious)
            return (true, "previous track")
        }
    }

    private static func postSystemDefinedKey(_ keyType: Int32) {
        onMain {
            for isDown in [true, false] {
                let flags = NSEvent.ModifierFlags(rawValue: isDown ? 0xa00 : 0xb00)
                let data1 = Int((keyType << 16) | (isDown ? 0xa00 : 0xb00))
                if let event = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                ), let cg = event.cgEvent {
                    cg.post(tap: .cghidEventTap)
                }
            }
        }
    }

    static var stayAwakeActive: Bool {
        awakeLock.lock()
        defer { awakeLock.unlock() }
        return isKeepingAwake
    }

    @discardableResult
    static func setStayAwake(_ enabled: Bool) -> Bool {
        awakeLock.lock()
        defer { awakeLock.unlock() }
        if enabled {
            if isKeepingAwake { return true }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Velora Action Mode Stay Awake" as CFString,
                &id)
            if result == kIOReturnSuccess {
                awakeAssertionID = id
                isKeepingAwake = true
                return true
            }
            return false
        } else {
            guard isKeepingAwake else { return true }
            IOPMAssertionRelease(awakeAssertionID)
            awakeAssertionID = 0
            isKeepingAwake = false
            return true
        }
    }

    private static func batterySummary() -> String {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              let first = list.first,
              let desc = IOPSGetPowerSourceDescription(blob, first)?.takeUnretainedValue() as? [String: Any]
        else { return "Desktop Mac (AC power)" }
        let pct = desc[kIOPSCurrentCapacityKey as String] as? Int ?? 0
        let charging = (desc[kIOPSIsChargingKey as String] as? Bool) == true
        let source = desc[kIOPSPowerSourceStateKey as String] as? String ?? ""
        let status = charging ? "charging" : (source == kIOPSACPowerValue ? "plugged in" : "on battery")
        return "Battery: \(pct)% (\(status))"
    }

    private static func diskSummary() -> String {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ]), let avail = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else {
            return "Disk info unavailable"
        }
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return "Disk: \(fmt.string(fromByteCount: avail)) free of \(fmt.string(fromByteCount: Int64(total)))"
    }

    private static func memorySummary() -> String {
        let total = ProcessInfo.processInfo.physicalMemory
        let fmt = ByteCountFormatter()
        fmt.countStyle = .memory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return "Memory: \(fmt.string(fromByteCount: Int64(total))) total"
        }
        let pageSize = UInt64(vm_kernel_page_size)
        let active = UInt64(stats.active_count + stats.wire_count + stats.compressor_page_count) * pageSize
        let freeEst = total > active ? total - active : 0
        return "Memory: ~\(fmt.string(fromByteCount: Int64(freeEst))) available of \(fmt.string(fromByteCount: Int64(total)))"
    }

    private static func nowPlayingSummary() -> String {
        let running = Set(onMain {
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() }
        })
        if running.contains("com.spotify.client"),
           let track = runAppleScriptOutput(
            "tell application \"Spotify\"\n"
            + "if player state is playing then\n"
            + "return \"Spotify: \" & name of current track & \" — \" & artist of current track\n"
            + "end if\nend tell"), !track.isEmpty {
            return track
        }
        if running.contains("com.apple.music"),
           let track = runAppleScriptOutput(
            "tell application \"Music\"\n"
            + "if player state is playing then\n"
            + "return \"Music: \" & name of current track & \" — \" & artist of current track\n"
            + "end if\nend tell"), !track.isEmpty {
            return track
        }
        return "Nothing playing in Spotify or Music"
    }

    private static func listOpenWindows(filtering target: String?) -> (ok: Bool, detail: String) {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return (false, "could not read window list")
        }
        let needle = target?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var entries: [String] = []
        var seen: Set<String> = []
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !owner.isEmpty, owner != "Velora" else { continue }
            let title = (info[kCGWindowName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty,
               !owner.lowercased().contains(needle),
               !title.lowercased().contains(needle) {
                continue
            }
            let item = title.isEmpty ? owner : "\(owner): \(String(title.prefix(40)))"
            if seen.insert(item).inserted {
                entries.append(item)
            }
            if entries.count >= 8 { break }
        }
        if entries.isEmpty {
            return (true, needle.isEmpty ? "No open windows found" : "No open windows matching \(needle)")
        }
        return (true, "Windows: " + entries.joined(separator: " · "))
    }

    private static func cpuSummary() -> String {
        let cores = ProcessInfo.processInfo.processorCount
        var loads = [Double](repeating: 0, count: 3)
        let count = getloadavg(&loads, 3)
        if count >= 1 {
            return String(format: "CPU: %d cores · load %.2f (1m)", cores, loads[0])
        }
        return "CPU: \(cores) cores"
    }

    private static func networkSummary() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return "Network unavailable"
        }
        defer { freeifaddrs(ifaddr) }
        var addresses: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    sa, socklen_t(sa.pointee.sa_len),
                    &host, socklen_t(host.count),
                    nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("169.254.") {
                        addresses.append("\(name): \(ip)")
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        if addresses.isEmpty { return "Offline (no active IPv4 interface)" }
        return "Network: " + addresses.prefix(3).joined(separator: " · ")
    }

    private static func readActiveBrowserPage(
        appName: String, isSafari: Bool
    ) -> (ok: Bool, detail: String, answer: String?) {
        guard !appName.isEmpty else { return (false, "no supported browser running", nil) }
        // Title, address, then the text a reader sees. Waits for nothing: the
        // caller asks again while a page is still loading.
        let js = "document.title + '\\n' + location.href + '\\n' + (document.readyState === 'loading' || !document.body ? '' : (document.querySelector('article, main') || document.body).innerText.slice(0,\(pageCharacters)))"
        let tab = isSafari ? "current tab" : "active tab"
        let script = isSafari
            ? "tell application \"Safari\" to do JavaScript \(appleScriptLiteral(js)) in current tab of front window"
            : "tell application \(appleScriptLiteral(appName)) to execute active tab of front window javascript \(appleScriptLiteral(js))"
        if let text = runAppleScriptOutput(script), !text.isEmpty {
            return (true, "read page from \(appName)", text)
        }
        // "Allow JavaScript from Apple Events" is off in most browsers. The
        // executor then reads the page's text through Accessibility.
        let name = isSafari ? "name" : "title"
        let meta = runAppleScriptOutput(
            "tell application \(appleScriptLiteral(appName)) to return (\(name) of \(tab) of front window) & linefeed & (URL of \(tab) of front window)")
        return (false, meta.map { "only the title could be read: \($0)" }
            ?? "could not read the page in \(appName)", nil)
    }

    private static let pageCharacters = 20_000

    /// A tab shortcut, only when it lands in the browser it is meant for.
    /// ⌘W anywhere else closes someone's window.
    private static func browserShortcut(
        _ key: String, _ flags: CGEventFlags, in appName: String, _ done: String
    ) -> (ok: Bool, detail: String, answer: String?) {
        let front = onMain { NSWorkspace.shared.frontmostApplication }
        guard let front, ActionBrowsers.contains(front.bundleIdentifier),
              AppMatcher.namesSameApp(front.localizedName ?? "", appName) else {
            return (false, "\(appName) is not in front", nil)
        }
        return (sendShortcut(key, flags: flags), done, nil)
    }

    private static func searchBrowserBookmarks(query: String?) -> (ok: Bool, detail: String, answer: String?) {
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let home = NSHomeDirectory()
        let bookmarkFiles = [
            "\(home)/Library/Application Support/Google/Chrome/Default/Bookmarks",
            "\(home)/Library/Application Support/BraveSoftware/Brave-Browser/Default/Bookmarks",
            "\(home)/Library/Application Support/Arc/User Data/Default/Bookmarks",
            "\(home)/Library/Application Support/Microsoft Edge/Default/Bookmarks",
        ]
        var matches: [String] = []
        func walk(_ node: Any) {
            guard matches.count < 8 else { return }
            if let dict = node as? [String: Any] {
                if let url = dict["url"] as? String, !url.isEmpty {
                    let name = (dict["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if needle.isEmpty || name.lowercased().contains(needle) || url.lowercased().contains(needle) {
                        matches.append(name.isEmpty ? url : "\(name) (\(url))")
                    }
                }
                if let children = dict["children"] as? [Any] {
                    for child in children { walk(child) }
                }
            }
        }
        for path in bookmarkFiles {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let roots = obj["roots"] as? [String: Any] else { continue }
            for (_, rootNode) in roots { walk(rootNode) }
            if matches.count >= 8 { break }
        }
        if matches.isEmpty {
            return (true, "no bookmarks matched", needle.isEmpty ? "No Chromium bookmarks found" : "No bookmarks matching \"\(needle)\"")
        }
        return (true, "found \(matches.count) bookmarks", matches.joined(separator: "\n"))
    }

    private static func recentDownloadsSummary(filter: String?) -> (ok: Bool, detail: String, answer: String?) {
        let downloads = URL(fileURLWithPath: "\(NSHomeDirectory())/Downloads")
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: downloads,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (false, "could not read ~/Downloads", nil)
        }
        let needle = filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let sorted = urls
            .filter { needle.isEmpty || $0.lastPathComponent.lowercased().contains(needle) }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        if sorted.isEmpty {
            return (true, "no downloads found", "No recent downloads found")
        }
        let paths = sorted.prefix(12).map { ($0.path as NSString).abbreviatingWithTildeInPath }
        return (true, "listed \(paths.count) downloads", paths.joined(separator: "\n"))
    }

    private static func resolveTmuxTarget(tmuxPath: String, hint: String?) -> String? {
        let res = runSubprocess(
            executable: tmuxPath,
            arguments: ["list-sessions", "-F", "#{session_name}"],
            cwd: nil, timeoutSeconds: 4)
        let sessions = res.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !sessions.isEmpty else { return nil }
        if let hint = hint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !hint.isEmpty {
            if let exact = sessions.first(where: { $0.lowercased() == hint }) { return exact }
            return sessions.first { $0.lowercased().contains(hint) }
        }
        return sessions.first
    }

    /// False at a shell prompt, where the text would run as a command.
    private static func runsAgent(tmuxPath: String, session: String) -> Bool {
        let program = runSubprocess(
            executable: tmuxPath, arguments: ["display-message", "-p", "-t", session, "#{pane_current_command}"],
            cwd: nil, timeoutSeconds: 4).output.trimmingCharacters(in: .whitespacesAndNewlines)
        return !program.isEmpty && !["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "ssh"]
            .contains(program.replacingOccurrences(of: "-", with: ""))
    }

    static func runSubprocess(
        executable: String,
        arguments: [String],
        cwd: String?,
        timeoutSeconds: Int,
        isCancelled: () -> Bool = { false }
    ) -> (exitCode: Int32, output: String, timedOut: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        // The end of a long log is where the result is.
        let kept = 24_000
        let lock = NSLock()
        var output = Data()
        let closed = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                closed.signal()
                return
            }
            lock.lock()
            output.append(chunk)
            if output.count > kept * 2 { output = Data(output.suffix(kept)) }
            lock.unlock()
        }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return (-1, error.localizedDescription, false) }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var stopped = false
        while done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            if Date() < deadline, !isCancelled() { continue }
            stopped = true
            // Its children too: ending the shell alone leaves the tests running.
            let tree = descendants(of: process.processIdentifier)
            for pid in tree { kill(pid, SIGTERM) }
            if done.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
                for pid in tree { kill(pid, SIGKILL) }
                _ = done.wait(timeout: .now() + .milliseconds(500))
            }
            break
        }
        // A server left running keeps the pipe open, so do not wait for it.
        _ = closed.wait(timeout: .now() + .milliseconds(200))
        lock.lock()
        let text = String(decoding: output.suffix(kept), as: UTF8.self)
        lock.unlock()
        return (stopped ? -1 : process.terminationStatus, text, stopped)
    }

    private static func descendants(of root: pid_t) -> [pid_t] {
        var found = [root]
        var next = 0
        while next < found.count {
            var children = [pid_t](repeating: 0, count: 256)
            let count = proc_listchildpids(
                found[next], &children, Int32(children.count * MemoryLayout<pid_t>.size))
            next += 1
            found += children.prefix(max(0, Int(count))).filter { $0 > 0 && !found.contains($0) }
        }
        return found
    }

    private static func resolveRunningApp(named query: String) -> NSRunningApplication? {
        let apps: [NSRunningApplication] = onMain {
            NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && !$0.isTerminated && $0.localizedName != nil
            }
        }
        let names = apps.compactMap { $0.localizedName }
        guard let idx = AppMatcher.bestMatch(for: query, in: names),
              idx >= 0, idx < apps.count else { return nil }
        return apps[idx]
    }

    private static func primaryAXWindow(of appElement: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                return (ref as! AXUIElement)
            }
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let list = windowsRef as? [AXUIElement], let first = list.first {
            return first
        }
        return nil
    }

    private static func targetTileFrame(for action: String, window: AXUIElement) -> CGRect? {
        // NSScreen coordinates have origin at bottom-left of primary display;
        // Accessibility coordinates have origin at top-left of primary display.
        return onMain {
            guard let primary = NSScreen.screens.first else { return nil }
            let primaryHeight = primary.frame.height
            let screen = NSScreen.main ?? primary
            let visible = screen.visibleFrame
            let axTop = primaryHeight - (visible.origin.y + visible.height)
            let axRect = CGRect(x: visible.origin.x, y: axTop, width: visible.width, height: visible.height)
            switch action {
            case "tile_left":
                return CGRect(x: axRect.minX, y: axRect.minY, width: floor(axRect.width / 2), height: axRect.height)
            case "tile_right":
                let half = floor(axRect.width / 2)
                return CGRect(x: axRect.minX + half, y: axRect.minY, width: axRect.width - half, height: axRect.height)
            case "tile_maximize":
                return axRect
            case "tile_center":
                let w = floor(axRect.width * 0.72)
                let h = floor(axRect.height * 0.80)
                return CGRect(
                    x: axRect.minX + floor((axRect.width - w) / 2),
                    y: axRect.minY + floor((axRect.height - h) / 2),
                    width: w, height: h)
            default:
                return nil
            }
        }
    }

    private static func clampVolumeDelta(_ value: String?) -> Int {
        guard let raw = value.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else {
            return 10
        }
        return max(1, min(50, raw))
    }

    private static func resolvedPath(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let expanded = (raw as NSString).expandingTildeInPath
        return FileManager.default.fileExists(atPath: expanded) ? expanded : nil
    }

    private static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"\(escaped)\""
    }

    private static func runAppleScript(_ source: String) -> Bool {
        runAppleScriptOutput(source) != nil
    }

    private static func runAppleScriptOutput(_ source: String) -> String? {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let descriptor = script.executeAndReturnError(&error)
        guard error == nil else { return nil }
        return descriptor.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }
}
