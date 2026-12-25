// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation

/// One control of a pretend app.
struct FakeControl {
    var role: String
    var label: String
    var text = ""
    var toggle: ActionToggleState?
    var selected = false
    /// Index in `FakeApp.controls` of the row or sheet it sits in.
    var parent: Int?
    /// What pressing it does to the Mac.
    var onPress: ((FakeActionHost) -> Void)?

    static func button(_ label: String, in parent: Int? = nil,
                       _ onPress: ((FakeActionHost) -> Void)? = nil) -> FakeControl {
        FakeControl(role: "AXButton", label: label, parent: parent, onPress: onPress ?? { _ in })
    }
    static func field(_ label: String, role: String = "AXTextArea", text: String = "") -> FakeControl {
        FakeControl(role: role, label: label, text: text)
    }
    static func text(_ label: String, in parent: Int? = nil) -> FakeControl {
        FakeControl(role: "AXStaticText", label: label, parent: parent)
    }
}

/// A pretend app: a window title, a page, and controls that do things.
final class FakeApp {
    let name: String
    let bundleID: String
    var title: String
    var url: String?
    var controls: [FakeControl]
    var focused: Int?
    var menus: [[String]] = []
    var complete = true
    /// Text that left its composer.
    var sent: [String] = []
    /// Handles a key the app has a use for; false leaves it to the default.
    var onKey: ((FakeActionHost, String, [String]) -> Bool)?

    init(_ name: String, _ bundleID: String, title: String? = nil, url: String? = nil,
         _ controls: [FakeControl] = []) {
        self.name = name
        self.bundleID = bundleID
        self.title = title ?? name
        self.url = url
        self.controls = controls
    }

    func index(of label: String) -> Int? { controls.firstIndex { $0.label == label } }

    /// Swap a control's name, as a page that redraws does.
    func rename(_ label: String, to new: String) {
        if let index = index(of: label) { controls[index].label = new }
    }
}

/// A scripted Mac. Apps have controls that react, time passes only when
/// something sleeps, and everything done to it is written down. No real app,
/// file or network is touched.
final class FakeActionHost: ActionHost {
    var apps: [FakeApp] = []
    var front: FakeApp?
    /// Everything that happened, in order: "press Send", "key cmd+k".
    private(set) var log: [String] = []
    private(set) var clock: TimeInterval = 0
    private(set) var snapshots = 0
    private(set) var lastSnapshotID = ""

    // What the machine is like.
    var locked = false
    var secureInput = false
    var shellAccessEnabled = false
    var background = false
    var interaction = ActionInteractionState.ready
    var failureReason: String?
    /// Results of `runTool`, by the step's title; anything else just works.
    var tools: (ActionStep) -> ActionToolResult = { _ in .done("ok") }
    private(set) var toolSteps: [ActionStep] = []
    var media = ActionMediaControlResult.unavailable
    var videoReceipt: ActionVideoReceipt?
    private(set) var playedFrom: [URL] = []
    private(set) var sawCancelDuringPlay: Bool?
    private(set) var openedURLs: [URL] = []
    /// The next presses find that the control moved.
    var stalePresses = 0
    /// What the screen does at that moment.
    var onStale: (() -> Void)?
    /// Runs before each step touches the machine, and on each wait.
    var onAct: ((String) -> Void)?
    var onSleep: (() -> Void)?
    var onEndInputSession: (() -> Void)?
    private(set) var sessions = 0

    init(_ apps: [FakeApp] = []) {
        self.apps = apps
        front = apps.first
    }

    // MARK: For the routed-host tests, which only care who is in front

    var appsByName: [String: (name: String, bundleID: String)] {
        get { Dictionary(uniqueKeysWithValues: apps.map { ($0.name, ($0.name, $0.bundleID)) }) }
        set { apps = newValue.values.map { app(named: $0.name, $0.bundleID) } }
    }
    var frontmost: (name: String, bundleID: String)? {
        get { front.map { ($0.name, $0.bundleID) } }
        set { front = newValue.map { app(named: $0.name, $0.bundleID) } }
    }
    var foregroundWindowValue: ActionWindowIdentity?
    /// The window the app comes forward with, when not the one it was driven in.
    var windowAfterForward: ActionWindowIdentity?

    private func app(named name: String, _ bundleID: String) -> FakeApp {
        if let known = apps.first(where: { $0.bundleID == bundleID }) { return known }
        let made = FakeApp(name, bundleID)
        apps.append(made)
        return made
    }

    private func did(_ what: String) {
        onAct?(what)
        log.append(what)
    }

    // MARK: ActionHost

    func beginActionInputSession(command: String) { sessions += 1 }
    func endActionInputSession() {
        sessions -= 1
        onEndInputSession?()
    }
    func prepareInteraction() -> ActionInteractionState { interaction }

    func openApp(named name: String) -> String? {
        did("openApp(\(name))")
        guard let index = AppMatcher.bestMatch(for: name, in: apps.map(\.name)) else { return nil }
        front = apps[index]
        return apps[index].name
    }

    func openURL(_ url: URL) -> Bool {
        did("openURL \(url.absoluteString)")
        openedURLs.append(url)
        if url.scheme?.hasPrefix("http") == true,
           let browser = apps.first(where: { ActionBrowsers.contains($0.bundleID) }) {
            front = browser
            browser.url = url.absoluteString
        }
        return true
    }

    func frontmostApp() -> (name: String, bundleID: String)? { frontmost }
    func frontmostWindowTitle() -> String? { front?.title }
    func frontmostPageURL() -> String? { front?.url }
    func actionWindow() -> ActionWindowIdentity? { foregroundWindowValue }
    var isDrivingInBackground: Bool { background }
    func takeForeground() -> Bool {
        did("takeForeground")
        background = false
        foregroundWindowValue = windowAfterForward ?? foregroundWindowValue
        return true
    }

    func uiSnapshot() -> ActionUISnapshot? {
        guard let front else { return nil }
        snapshots += 1
        lastSnapshotID = "s\(snapshots)"
        var elements = [ActionUIElement(
            index: 0, parentIndex: nil, depth: 0, role: "AXWindow", label: front.title, frame: nil, actions: [])]
        for (index, control) in front.controls.enumerated() {
            let editable = ActionSafetyGate.isEditable(control.role)
            elements.append(ActionUIElement(
                index: index + 1, parentIndex: (control.parent ?? -1) + 1, depth: 1,
                role: control.role, label: control.label, frame: nil,
                actions: control.onPress != nil ? [ActionUICapability.axPress]
                    : editable ? [ActionUICapability.axFocus] : [],
                selected: control.selected, focused: front.focused == index, toggle: control.toggle,
                settable: control.toggle.map { [$0 == .on ? .off : .on] } ?? []))
        }
        let bar = front.menus.isEmpty ? nil : ActionMenuBar(
            complete: true, top: front.menus.reduce(into: []) { if !$0.contains($1[0]) { $0.append($1[0]) } },
            items: front.menus)
        return ActionUISnapshot(
            id: lastSnapshotID, appName: front.name, bundleID: front.bundleID, windowTitle: front.title,
            complete: front.complete, elements: elements, menuBar: bar)
    }

    private var focusedControl: FakeControl? { front.flatMap { app in app.focused.map { app.controls[$0] } } }
    func focusedElementLabel() -> String? { focusedControl?.label }
    /// Behind the user's window nothing says which field has the keyboard.
    func focusedElementRole() -> String? { background ? nil : focusedControl?.role }
    /// False for a field that keeps its text to itself.
    var showsFieldText = true
    func focusedText() -> String? { showsFieldText ? focusedControl?.text : nil }
    var clipboardGeneration = 0
    var clipboardText = ""

    func pressElement(_ element: ActionUIElement, snapshotID: String) -> ActionPressResult {
        guard snapshotID == lastSnapshotID, let front else { return .stale }
        if stalePresses > 0 {
            stalePresses -= 1
            log.append("stale \(element.label ?? "")")
            onStale?()
            return .stale
        }
        let control = front.controls[element.index - 1]
        if ActionSafetyGate.isEditable(control.role) {
            front.focused = element.index - 1
            log.append("focus \(control.label)")
            return .pressed
        }
        did("press \(control.label)")
        control.onPress?(self)
        return .pressed
    }

    func setElement(_ element: ActionUIElement, snapshotID: String, state: ActionUISetState) -> ActionUISetResult {
        guard snapshotID == lastSnapshotID, let front else { return .stale }
        if stalePresses > 0 {
            stalePresses -= 1
            onStale?()
            return .stale
        }
        did("set \(element.label ?? "") \(state.rawValue)")
        front.controls[element.index - 1].toggle = state == .on ? .on : .off
        return .verified
    }

    func pressMenuItem(path: [String], snapshotID: String) -> ActionPressResult {
        guard snapshotID == lastSnapshotID else { return .stale }
        did("menu \(path.joined(separator: " > "))")
        return .pressed
    }

    /// Finding text in a huge window reveals it.
    func findUI(text: String) -> Bool {
        log.append("find \(text)")
        front?.complete = true
        return true
    }

    func typeText(_ text: String, expecting bundleID: String?) -> Bool {
        guard bundleID == front?.bundleID, let index = front?.focused else { return false }
        did("type \(text)")
        front?.controls[index].text += text
        return true
    }

    func writeText(_ text: String, into element: ActionUIElement, snapshotID: String, replace: Bool) -> Bool {
        guard background, snapshotID == lastSnapshotID, let front else { return false }
        did("write \(text)")
        front.controls[element.index - 1].text = text
        front.focused = element.index - 1
        return true
    }

    func pressKey(name: String, mods: [String], expecting bundleID: String?) -> Bool {
        guard bundleID == front?.bundleID, let front else { return false }
        did("key " + (mods + [name]).joined(separator: "+"))
        if front.onKey?(self, name, mods) == true { return true }
        guard let index = front.focused else { return true }
        if name == "a", mods == ["cmd"] {
            front.controls[index].text = ""
        } else if name == "v", mods == ["cmd"] {
            front.controls[index].text += clipboardText
        } else if name == "return" {
            // Return in a composer sends what is in it.
            front.sent.append(front.controls[index].text)
            front.controls[index].text = ""
        }
        return true
    }

    var hasFocusedTextTarget: Bool { focusedControl.map { ActionSafetyGate.isEditable($0.role) } ?? false }
    var canPostInput: Bool { !secureInput }
    var screenIsLocked: Bool { locked }
    var actionFailureReason: String? { failureReason }
    func sleep(ms: Int) {
        clock += Double(ms) / 1_000
        onSleep?()
    }
    func now() -> TimeInterval { clock }

    func mediaControl(_ state: ActionMediaState) -> ActionMediaControlResult {
        did("media \(state.rawValue)")
        return media
    }

    func playFirstVideo(from resultsURL: URL, isCancelled: () -> Bool) -> ActionVideoReceipt? {
        playedFrom.append(resultsURL)
        did("playFirstVideo")
        sawCancelDuringPlay = isCancelled()
        return isCancelled() ? nil : videoReceipt
    }

    func runTool(_ step: ActionStep, isCancelled: @escaping () -> Bool) -> ActionToolResult {
        did("tool \(step.title)")
        toolSteps.append(step)
        return tools(step)
    }
}

/// Says each turn's lines the way a model writes them: one JSON object per
/// line, ending in `done` when the task is finished.
final class ScriptedPlanner: ActionTurnPlanner {
    private var turns: [String]
    private var pending: [ActionPlannerEvent] = []
    /// Model calls made. The number that costs seconds.
    private(set) var calls = 0
    private(set) var context: [String: Any] = [:]
    private(set) var observations: [[String: Any]] = []
    private(set) var ended = false

    init(_ turns: String...) { self.turns = turns }

    private func speak() {
        calls += 1
        guard !turns.isEmpty else {
            pending = [.failure(reason: "planner script exhausted", code: "failed")]
            return
        }
        pending = []
        var done = false
        var summary = ""
        for line in turns.removeFirst().split(separator: "\n") {
            let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
                ?? ["do": "malformed", "text": String(line)]
            if object["do"] as? String == "done" {
                done = true
                summary = object["summary"] as? String ?? ""
            } else {
                pending.append(.step(object))
            }
        }
        pending.append(.end(done: done, summary: summary))
    }

    func start(transcript: String, context: [String: Any]) {
        self.context = context
        speak()
    }
    func observe(_ observation: [String: Any]) {
        observations.append(observation)
        speak()
    }
    func next() -> ActionPlannerEvent { pending.removeFirst() }
    var waiting: Int { pending.reduce(0) { if case .step = $1 { return $0 + 1 } else { return $0 } } }
    func end() { ended = true }
}

final class FakeAgentActionCore: AgentActionCoordinating {
    private(set) var isRunning = false
    private(set) var isExecuting = false
    private(set) var performCount = 0
    private(set) var cancelCount = 0
    private(set) var handledEvents = 0
    private(set) var answers: [Bool] = []
    var pendingHold: ActionHold?
    private(set) var activeActionID: String? = "engine-task"
    private var completion: ((ActionResult) -> Void)?

    func perform(transcript: String, context: ActionContextSnapshot, execute: Bool, sends: ActionSendPolicy,
                 progress: ((ActionProgress) -> Void)?, completion: @escaping (ActionResult) -> Void) {
        performCount += 1
        isRunning = true
        isExecuting = execute
        self.completion = completion
    }

    func cancel() { cancelCount += 1 }
    func answerHold(_ yes: Bool) -> Bool {
        answers.append(yes)
        return pendingHold != nil
    }
    func handle(_ event: EngineEvent) { handledEvents += 1 }

    func complete(_ result: ActionResult) {
        isRunning = false
        isExecuting = false
        activeActionID = nil
        let callback = completion
        completion = nil
        callback?(result)
    }
}

final class FakeNativeMediaProvider: NativeMediaProvider {
    let bundleID = "com.apple.Music"
    private let pid: Int
    private(set) var commands: [ActionMediaState] = []
    private(set) var permissionPrompts: [Bool] = []
    var permissionStatus: OSStatus = noErr

    init(pid: Int = 900) { self.pid = pid }

    func permission(_ state: ActionMediaState, target: ActionProcessIdentity, askUserIfNeeded: Bool) -> OSStatus {
        permissionPrompts.append(askUserIfNeeded)
        return permissionStatus
    }

    func send(_ state: ActionMediaState, target: ActionProcessIdentity, maySend: () -> Bool) -> Bool {
        guard maySend() else { return false }
        commands.append(state)
        return target.bundleID == bundleID && target.pid == pid
    }
}
#endif
