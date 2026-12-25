import AppKit
import ApplicationServices
import Foundation

enum ActionBrowsers {
    static let bundleIDs: Set<String> = Set(
        ModeCategory.byBundleID
            .filter { $0.value == .browser }
            .map { $0.key.lowercased() })

    static func contains(_ bundleID: String?) -> Bool {
        bundleID.map { bundleIDs.contains($0.lowercased()) } ?? false
    }
}

enum ActionInteractionState: Equatable {
    case ready
    /// The user is working in the window this action drives.
    case deferred
    case refused
}

struct ActionWindowIdentity: Equatable {
    let name: String
    let bundleID: String
    let pid: Int
    let windowID: Int
    let processIdentity: CuaProcessIdentity?

    init(
        name: String, bundleID: String, pid: Int, windowID: Int,
        processIdentity: CuaProcessIdentity? = nil
    ) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
        self.windowID = windowID
        self.processIdentity = processIdentity?.pid == pid_t(pid)
            ? processIdentity : nil
    }
}

struct ActionProcessIdentity: Equatable {
    let name: String
    let bundleID: String
    let pid: Int
    let processIdentity: CuaProcessIdentity?

    init(
        name: String, bundleID: String, pid: Int,
        processIdentity: CuaProcessIdentity? = nil
    ) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
        self.processIdentity = processIdentity?.pid == pid_t(pid)
            ? processIdentity : nil
    }
}

enum ActionMediaState: String, Equatable {
    case play
    case pause
}

enum ActionMediaControlResult: Equatable {
    case verified
    /// This app has no exact control; the media key still can.
    case unavailable
    /// Something else changed. Never tried again.
    case misdirected
}

/// Outcome of one press.
enum ActionPressResult: Equatable {
    case pressed
    /// The control moved or changed first, so nothing was pressed.
    case stale
    /// The app reported an error; the press may still have run.
    case failed
}

/// Outcome of one `set`.
enum ActionUISetResult: Equatable {
    case verified
    /// Nothing was changed.
    case stale
    /// Changed, or tried to, and the control does not show it.
    case unverified
}

/// What a native tool did, and what it read, if anything.
struct ActionToolResult: Equatable {
    var ok: Bool
    var detail: String
    var output: String?

    static func done(_ detail: String, output: String? = nil) -> ActionToolResult {
        ActionToolResult(ok: true, detail: detail, output: output)
    }
    static func failed(_ detail: String) -> ActionToolResult {
        ActionToolResult(ok: false, detail: detail)
    }
}

/// Everything an action needs from the machine. Split out so the step logic,
/// where a bug sends a message to the wrong person, runs headlessly against a
/// scripted host.
///
/// A host performs; it does not judge. `ActionSafetyGate` has already allowed
/// whatever arrives here.
protocol ActionHost: AnyObject {
    /// One host serves every action; these mark where one ends.
    func beginActionInputSession(command: String)
    func endActionInputSession()
    /// Whether the user is out of the way of the window being driven.
    func prepareInteraction() -> ActionInteractionState

    // MARK: Apps and windows

    /// Launch or switch to an app; returns the name it resolved to.
    func openApp(named name: String) -> String?
    func openURL(_ url: URL) -> Bool
    /// The app this action is working in: the frontmost one, or a background
    /// host's target.
    func frontmostApp() -> (name: String, bundleID: String)?
    func frontmostWindowTitle() -> String?
    func frontmostPageURL() -> String?
    func actionWindow() -> ActionWindowIdentity?
    /// True while driving a window the user is not looking at.
    var isDrivingInBackground: Bool { get }
    /// Bring that window to the front and drive it there from now on. Keys and
    /// anything that needs the user's Return happen in view.
    func takeForeground() -> Bool

    // MARK: Reading and pressing

    func uiSnapshot() -> ActionUISnapshot?
    /// What the focused element is called. Never its value.
    func focusedElementLabel() -> String?
    func focusedElementRole() -> String?
    /// Text in the focused field, for checking that a message left it.
    func focusedText() -> String?
    /// Goes up whenever something is copied, which is all a "Copy link"
    /// button does.
    var clipboardGeneration: Int { get }
    var clipboardText: String { get }
    /// Acts on one control of the snapshot taken last, or refuses if it moved.
    func pressElement(_ element: ActionUIElement, snapshotID: String) -> ActionPressResult
    func setElement(_ element: ActionUIElement, snapshotID: String,
                    state: ActionUISetState) -> ActionUISetResult
    func pressMenuItem(path: [String], snapshotID: String) -> ActionPressResult
    /// Look for this text in a window too large to list; the next snapshot
    /// holds what was found.
    func findUI(text: String) -> Bool

    // MARK: Keyboard

    /// Type at the caret of the focused field, in the app `bundleID`.
    func typeText(_ text: String, expecting bundleID: String?) -> Bool
    /// Write into one control without focusing it (background windows).
    func writeText(_ text: String, into element: ActionUIElement,
                   snapshotID: String, replace: Bool) -> Bool
    func pressKey(name: String, mods: [String], expecting bundleID: String?) -> Bool
    /// True once a text field has the keyboard.
    var hasFocusedTextTarget: Bool { get }
    var canPostInput: Bool { get }
    var screenIsLocked: Bool { get }
    /// Set when the action must stop: something may have run that cannot be
    /// repeated safely.
    var actionFailureReason: String? { get }
    func sleep(ms: Int)
    /// Monotonic seconds.
    func now() -> TimeInterval

    // MARK: Native tools

    var shellAccessEnabled: Bool { get }
    func mediaControl(_ state: ActionMediaState) -> ActionMediaControlResult
    /// Press the first video on a YouTube results page and prove it plays.
    func playFirstVideo(from resultsURL: URL, isCancelled: () -> Bool) -> ActionVideoReceipt?
    /// Every step that needs no window: volume, tabs, files, notes, shell.
    func runTool(_ step: ActionStep, isCancelled: @escaping () -> Bool) -> ActionToolResult
}

extension ActionHost {
    var isDrivingInBackground: Bool { false }
    func takeForeground() -> Bool { true }
    var actionFailureReason: String? { nil }
    func endActionInputSession() {}
    func prepareInteraction() -> ActionInteractionState { .ready }
    func actionWindow() -> ActionWindowIdentity? { nil }
    func focusedText() -> String? { nil }
    func writeText(_ text: String, into element: ActionUIElement,
                   snapshotID: String, replace: Bool) -> Bool { false }
    func mediaControl(_ state: ActionMediaState) -> ActionMediaControlResult { .unavailable }
    func playFirstVideo(from resultsURL: URL, isCancelled: () -> Bool) -> ActionVideoReceipt? { nil }
    var shellAccessEnabled: Bool { false }
    var clipboardGeneration: Int { NSPasteboard.general.changeCount }
    var clipboardText: String { NSPasteboard.general.string(forType: .string) ?? "" }
}
