import Foundation

enum ActionStepOutcome: Equatable {
    /// Done. `output` is what the step read, for the planner.
    case done(output: String? = nil)
    /// Did not happen; the planner may try another way.
    case missed(String)
    /// The action ends here.
    case stopped(String)
    /// The user said no, or did not answer.
    case declined
    case cancelled
}

/// Runs one action's steps, one at a time, as they arrive.
///
/// It keeps what a person would keep in mind while working: which app this is
/// about, what is on screen (`refs`), and what has been typed but not sent
/// (`draft`). Each step goes through the same four moves:
///
///     find the control  →  ask the gate  →  do it  →  check that it took
final class ActionExecutor {
    enum Wait {
        static let app: TimeInterval = 6
        static let control: TimeInterval = 2.5
        static let focus: TimeInterval = 1.5
        static let sent: TimeInterval = 1.2
        static let page: TimeInterval = 8
        static let pollMs = 60
        /// Lets a press or a key reach the app before the next look.
        static let settleMs = 90
    }

    private let host: ActionHost
    private let command: String
    /// Blocks until the user answers.
    private let approve: (ActionHold) -> Bool
    private let isCancelled: () -> Bool

    private(set) var refs = ActionUIRefs()
    private(set) var draft = ""
    /// Text this action can hand to the next one ("now send that to…").
    private(set) var lastText = ""
    private(set) var lastAnswer: String?
    /// A press or menu command that changed nothing on screen.
    private(set) var unconfirmed: String?
    /// What was read during this action, and the site it came from.
    private var seen: [(site: String, text: String)] = []
    private var draftField: ActionTouch?
    /// What went into a search or address field since the last Return.
    private var lookup = ""
    /// The question the user said yes to for the step being run.
    private var approved: ActionHold?
    private var app: (name: String, bundleID: String)?
    /// The screen may have changed since `refs` last looked.
    private var dirty = true
    private var openedPage: URL?

    init(host: ActionHost, command: String,
         approve: @escaping (ActionHold) -> Bool,
         isCancelled: @escaping () -> Bool) {
        self.host = host
        self.command = command
        self.approve = approve
        self.isCancelled = isCancelled
        app = host.frontmostApp()
    }

    func run(_ step: ActionStep) -> ActionStepOutcome {
        guard case .key(let name, let mods, let times) = step, times > 1, !step.onlyMoves else { return runOnce(step) }
        // One press can open the dialog the next one would answer, so each is
        // looked at, judged and asked about by itself.
        for pressed in 0..<times {
            let outcome = runOnce(.key(name: name, mods: mods, times: 1))
            if case .done = outcome { continue }
            guard pressed > 0, case .missed(let why) = outcome else { return outcome }
            return .missed("pressed \(pressed) of \(times) times, then \(why)")
        }
        return .done()
    }

    private func runOnce(_ step: ActionStep) -> ActionStepOutcome {
        if isCancelled() { return .cancelled }
        if let reason = host.actionFailureReason { return .stopped(reason) }
        if step.actsOnFrontApp, let blocked = blocker(for: step) { return blocked }

        let outcome = judgeAndRun(step)
        if case .done = outcome {} else if let reason = host.actionFailureReason {
            return .stopped(reason)
        }
        return isCancelled() && outcome != .done() ? .cancelled : outcome
    }

    /// Why no step can act on the screen right now.
    private func blocker(for step: ActionStep) -> ActionStepOutcome? {
        if host.screenIsLocked { return .stopped("your Mac is locked") }
        if step.needsKeyboard, !host.canPostInput {
            return .stopped("a password field is active, so typing is blocked")
        }
        switch host.prepareInteraction() {
        case .ready: break
        case .deferred: return .stopped("you are using \(app?.name ?? "that window")")
        case .refused: return .stopped(host.actionFailureReason ?? "the window changed")
        }
        guard let front = host.frontmostApp() else { return .missed("no app is in front") }
        if let app, front.bundleID != app.bundleID {
            self.app = front
            dirty = true
            return .missed("\(front.name) came to the front instead of \(app.name)")
        }
        app = front
        return nil
    }

    private func judgeAndRun(_ step: ActionStep) -> ActionStepOutcome {
        var control: ActionUIElement?
        // Keys go wherever the keyboard is, so a window behind the user's comes
        // forward before the gate looks at it, not after.
        if host.isDrivingInBackground,
           step.usesFrontWindow || ((step.needsKeyboard || step.pastes) && step.target == nil),
           let blocked = bringForward(step, &control) { return blocked }
        if let target = step.target {
            switch resolve(target, editable: step.typesText) {
            case .success(let found): control = found
            case .failure(let miss): return .missed(miss.message)
            }
        } else if step.typesText, !waitForFocus() {
            return .missed("no text field has the keyboard")
        }

        approved = nil
        return authorize(step, &control) ?? perform(step, on: control)
    }

    // MARK: The gate

    /// Asks the gate, and the user if the gate says so, about the control the
    /// step is about to touch. Nil when it may go ahead.
    private func authorize(_ step: ActionStep, _ control: inout ActionUIElement?) -> ActionStepOutcome? {
        switch judge(step, control) {
        case .deny(let reason):
            return .stopped(reason)
        case .allow:
            break
        case .hold(let hold) where hold == approved:
            break
        case .hold(let hold):
            guard approve(hold) else { return isCancelled() ? .cancelled : .declined }
            approved = hold
            // The user read one question; the answer covers only that.
            dirty = true
            if step.actsOnFrontApp {
                if let blocked = blocker(for: step) { return blocked }
                if host.isDrivingInBackground, let blocked = bringForward(step, &control) { return blocked }
                if let target = step.target {
                    guard case .success(let again) = resolve(target, editable: step.typesText)
                    else { return .missed("\(target.shown) is gone") }
                    control = again
                }
                guard case .hold(let now) = judge(step, control), now == hold else {
                    return .missed("the screen changed while waiting")
                }
            }
        }
        return nil
    }

    private func judge(_ step: ActionStep, _ control: ActionUIElement?) -> ActionVerdict {
        ActionSafetyGate.judge(
            step, touching: control.map { ActionTouch(role: $0.role, label: refs.name(of: $0)) },
            in: scene(for: step))
    }

    /// Reads only what the gate needs for this step.
    private func scene(for step: ActionStep) -> ActionScene {
        var scene = ActionScene()
        scene.command = command
        scene.appName = app?.name ?? ""
        scene.bundleID = app?.bundleID ?? ""
        scene.draft = draft
        if step.pastes { scene.clipboard = host.clipboardText }
        if step.actsOnFrontApp {
            if dirty { look() }
            scene.windowTitle = refs.snapshot?.windowTitle ?? ""
            scene.dialogText = refs.dialogText
        }
        if step.needsKeyboard || step.pastes, step.target == nil {
            scene.focusedRole = host.focusedElementRole() ?? ""
            scene.focusedLabel = host.focusedElementLabel() ?? ""
        }
        // Text going back to the site it came from tells that site nothing new.
        switch step {
        case .key where step.pressesReturn && ActionSafetyGate.isLookup(role: scene.focusedRole, label: scene.focusedLabel):
            scene.entered = enteredText()
            let only = scene.entered?.count == 1 ? scene.entered?.first : nil
            scene.screenText = textSeen(outside: only.flatMap(ActionSafetyGate.address))
        case .openURL(let url): scene.screenText = textSeen(outside: url)
        case .browser("new_tab", let target?): scene.screenText = textSeen(outside: URL(string: target))
        default: break
        }
        return scene
    }

    /// An app can be slow to show what was just typed, so that counts as well.
    private func enteredText() -> [String]? {
        guard let shown = host.focusedText() else { return lookup.isEmpty ? nil : [lookup] }
        return lookup.isEmpty || shown.contains(lookup) ? [shown] : [shown, lookup]
    }

    // MARK: Finding things

    private func look() {
        refs.update(host.uiSnapshot())
        dirty = false
    }

    /// The control a step means. A ref that went stale is looked up once more
    /// on a fresh screen; a name is waited for, since the step before it may
    /// still be opening the view it lives in.
    private func resolve(_ target: ActionTarget, editable: Bool) -> Result<ActionUIElement, ActionStepError> {
        if let ref = target.ref {
            if !dirty, let element = refs.element(ref) { return field(element, ref, editable) }
            look()
            if let element = refs.element(ref) { return field(element, ref, editable) }
            guard target.label != nil else {
                return .failure(ActionStepError("\(ref) is no longer on screen"))
            }
        }
        let label = target.label ?? ""
        let deadline = host.now() + Wait.control
        var searched = false
        repeat {
            if dirty { look() }
            if let element = refs.element(labelled: label, editable: editable) {
                return .success(element)
            }
            // Too big to list in full: search it for the name instead.
            if refs.snapshot?.complete == false, !searched, host.findUI(text: label) {
                searched = true
                look()
                continue
            }
            host.sleep(ms: Wait.pollMs * 2)
            dirty = true
        } while host.now() < deadline && !isCancelled()
        return .failure(ActionStepError("nothing called “\(label)” is on screen"))
    }

    /// Finds a control again that moved before it was touched. Its name can lead
    /// to another one by now ("Delete", where "Archive" was), so the gate judges
    /// what was found.
    private func recover(_ step: ActionStep, _ control: inout ActionUIElement) -> ActionStepOutcome? {
        guard let target = step.target,
              case .success(let again) = resolve(target, editable: step.typesText),
              again.role == control.role else { return .missed("the control moved") }
        var found: ActionUIElement? = again
        if let blocked = authorize(step, &found) { return blocked }
        control = found ?? again
        return nil
    }

    /// Typing starts by pressing the field, so anything but a field would be
    /// pressed without the gate having seen a press.
    private func field(_ element: ActionUIElement, _ ref: String,
                       _ editable: Bool) -> Result<ActionUIElement, ActionStepError> {
        guard editable, !ActionSafetyGate.isEditable(element.role) else { return .success(element) }
        return .failure(ActionStepError(
            "\(ref) is a \(ActionUIRefs.role(element.role)), not a text field. If it opens the right place, "
                + "write {\"do\":\"press\",\"ref\":\"\(ref)\"} and stop to see the new SCREEN"))
    }

    private func waitForFocus() -> Bool {
        wait(Wait.focus) { host.hasFocusedTextTarget }
    }

    private func wait(_ seconds: TimeInterval, for ready: () -> Bool) -> Bool {
        let deadline = host.now() + seconds
        while true {
            if ready() { return true }
            guard host.now() < deadline, !isCancelled() else { return false }
            host.sleep(ms: Wait.pollMs)
        }
    }

    // MARK: Doing it

    private func perform(_ step: ActionStep, on control: ActionUIElement?) -> ActionStepOutcome {
        if case .pause = step {} else { unconfirmed = nil }
        switch step {
        case .openApp(let name):
            return openApp(name)
        case .openURL(let url):
            return openURL(url)
        case .press:
            return press(step, control!)
        case .typeText(let text, _, let replace):
            return type(text, step: step, into: control, replace: replace)
        case .key(let name, let mods, let times):
            return key(step, name, mods, times)
        case .set(_, let state):
            return set(step, control!, state)
        case .menu(let path):
            let outcome = menu(path)
            if case .done = outcome, step.pastes { rememberPaste() }
            return outcome
        case .find(let text):
            if dirty { look() }
            guard refs.shows(text) || host.findUI(text: text) else {
                return .missed("this window cannot be searched")
            }
            look()
            return .done()
        case .expect(let text, let timeoutMs):
            let shown = wait(Double(timeoutMs) / 1_000) {
                look()
                return refs.shows(text)
            }
            return shown ? .done() : .missed("“\(text)” never showed up")
        case .pause(let ms):
            host.sleep(ms: ms)
            dirty = true
            return .done()
        case .playYouTube(let query):
            return playYouTube(query)
        case .answer(let text?, _):
            lastAnswer = text
            return .done()
        case .system("media_play", _), .system("media_pause", _):
            return media(step)
        case .browser("read_page", _), .readDocument:
            return read(step)
        default:
            let result = host.runTool(step, isCancelled: isCancelled)
            dirty = true
            guard result.ok else { return .missed(result.detail) }
            if case .answer = step { lastAnswer = result.output }
            if case .clipboardWrite(let text) = step { lastText = text }
            if case .window = step { app = host.frontmostApp() ?? app }
            note(result.output)
            return .done(output: result.output)
        }
    }

    private func openApp(_ name: String) -> ActionStepOutcome {
        guard let opened = host.openApp(named: name) else {
            return .missed("there is no app called \(name)")
        }
        forgetDraft()
        let arrived = wait(Wait.app) {
            guard let front = host.frontmostApp(),
                  AppMatcher.namesSameApp(front.name, opened) else { return false }
            app = front
            return true
        }
        guard arrived else { return .missed("\(opened) did not come to the front") }
        // A cold launch is in front before it has a window.
        _ = wait(Wait.app) {
            look()
            return refs.snapshot.map { $0.elements.count > 1 } ?? false
        }
        return .done()
    }

    private func openURL(_ url: URL) -> ActionStepOutcome {
        let before = host.frontmostApp()
        guard host.openURL(url) else { return .missed("the link did not open") }
        forgetDraft()
        openedPage = url
        let isWeb = url.scheme?.hasPrefix("http") == true
        _ = wait(isWeb ? Wait.app : Wait.control) {
            guard let front = host.frontmostApp() else { return false }
            app = front
            return isWeb ? ActionBrowsers.contains(front.bundleID) : front.bundleID != before?.bundleID
        }
        return .done()
    }

    private func press(_ step: ActionStep, _ first: ActionUIElement) -> ActionStepOutcome {
        var control = first
        for attempt in 0..<2 {
            guard let id = refs.snapshot?.id else { return .missed("the screen cannot be read") }
            let before = refs.fingerprint
            let copied = host.clipboardGeneration
            switch host.pressElement(control, snapshotID: id) {
            case .pressed:
                settle()
                if ActionSafetyGate.isEditable(control.role) { return .done() }
                look()
                let label = refs.name(of: control)
                if refs.fingerprint == before, host.clipboardGeneration == copied {
                    unconfirmed = "“\(label)” changed nothing on screen"
                }
                return committed(step)
            case .failed:
                dirty = true
                return .missed("\(step.title) was refused by \(app?.name ?? "the app")")
            case .stale:
                dirty = true
                guard attempt == 0 else { return .missed("the control moved") }
                if let blocked = recover(step, &control) { return blocked }
            }
        }
        return .missed("the control keeps moving")
    }

    private func set(_ step: ActionStep, _ first: ActionUIElement,
                     _ state: ActionUISetState) -> ActionStepOutcome {
        var control = first
        for attempt in 0..<2 {
            if state.holds(for: control) { return .done() }
            guard let id = refs.snapshot?.id else { return .missed("the screen cannot be read") }
            let result = host.setElement(control, snapshotID: id, state: state)
            dirty = true
            switch result {
            case .verified:
                return .done()
            case .unverified:
                return .missed("it did not turn \(state.rawValue)")
            case .stale:
                guard attempt == 0 else { return .missed("it cannot be set to \(state.rawValue)") }
                if let blocked = recover(step, &control) { return blocked }
            }
        }
        return .missed("it cannot be set to \(state.rawValue)")
    }

    private func menu(_ path: [String]) -> ActionStepOutcome {
        for _ in 0..<2 {
            if dirty { look() }
            guard let snapshot = refs.snapshot, let bar = snapshot.menuBar else {
                return .missed("\(app?.name ?? "this app") has no readable menu bar")
            }
            guard bar.entry(matching: path) != nil else {
                let near = bar.deepestPrefix(of: path)
                let options = near.children.prefix(12).joined(separator: ", ")
                return .missed("no menu item \(path.joined(separator: " > "))"
                    + (options.isEmpty ? "" : "; \(near.prefix.last ?? "the menu bar") has: \(options)"))
            }
            let result = host.pressMenuItem(path: path, snapshotID: snapshot.id)
            settle()
            switch result {
            case .pressed: return .done()
            case .failed: return .missed("the menu command was refused")
            case .stale: continue
            }
        }
        return .missed("the menu keeps changing")
    }

    private func type(_ text: String, step: ActionStep, into first: ActionUIElement?,
                      replace: Bool) -> ActionStepOutcome {
        var control = first
        if host.isDrivingInBackground, let field = control {
            if let id = refs.snapshot?.id, !field.inWebContent {
                let wrote = host.writeText(text, into: field, snapshotID: id, replace: replace)
                dirty = true
                guard wrote else { return .missed("the field did not take the text") }
                remember(text, in: ActionTouch(role: field.role, label: refs.name(of: field)))
                return .done()
            }
            if let blocked = bringForward(step, &control) { return blocked }
        }
        if let control {
            let focused = press(step, control)
            guard case .done = focused else { return focused }
        }
        guard waitForFocus() else { return .missed("the field did not take the keyboard") }
        // Focus can land somewhere else than where it was sent.
        let field = focus
        switch ActionSafetyGate.judge(step, touching: field, in: scene(for: step)) {
        case .allow: break
        case .deny(let reason): return .stopped(reason)
        case .hold(let hold):
            guard hold == approved else { return .missed("the keyboard is in another field") }
        }
        if replace, !host.pressKey(name: "a", mods: ["cmd"], expecting: app?.bundleID) {
            return .missed("the field could not be cleared")
        }
        guard host.typeText(text, expecting: app?.bundleID) else {
            dirty = true
            return .missed("typing was interrupted")
        }
        dirty = true
        // ⌘A does not select a command line, so there nothing was replaced.
        if replace, !isLine(field) { clearDraft() }
        remember(text, in: field)
        return .done()
    }

    private func key(_ step: ActionStep, _ name: String, _ mods: [String], _ times: Int) -> ActionStepOutcome {
        for count in 0..<times {
            if isCancelled() { return .cancelled }
            guard host.pressKey(name: name, mods: mods, expecting: app?.bundleID) else {
                return .missed("the key could not be pressed")
            }
            if count + 1 < times { host.sleep(ms: 25) }
        }
        if step.pastes { rememberPaste() }
        settle()
        guard step.pressesReturn else { return .done() }
        lookup = ""
        return committed(step)
    }

    /// The planner can paste what it never read, so it counts as read. A copied
    /// link is its own site's text.
    private func rememberPaste() {
        let text = host.clipboardText
        note(text, from: ActionSafetyGate.address(in: text)?.host?.lowercased() ?? "")
        remember(text, in: focus)
    }

    private var focus: ActionTouch {
        ActionTouch(role: host.focusedElementRole() ?? "", label: host.focusedElementLabel() ?? "")
    }

    /// After a step that may have sent the draft: the words must have left the
    /// field. Checked on screen, not by asking a model.
    private func committed(_ step: ActionStep) -> ActionStepOutcome {
        let isReturn = step.target == nil
        // A line that ran stays in the terminal's window as history.
        if isReturn, approved?.kind == .shell { clearDraft() }
        guard !draft.isEmpty else { return .done() }
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sends = isReturn && approved?.kind == .send
        let left = wait(sends ? Wait.sent : 0) { !(host.focusedText() ?? "").contains(words) }
        if left {
            clearDraft()
        } else if sends {
            return .missed("the text is still in the field; Return did not send it")
        } else if isReturn {
            draft += "\n"  // a new line in a document
        }
        return .done()
    }

    private func playYouTube(_ query: String) -> ActionStepOutcome {
        guard let results = YouTubeSkill.resultsURL(query: query), host.openURL(results) else {
            return .missed("YouTube did not open")
        }
        guard let video = host.playFirstVideo(from: results, isCancelled: isCancelled) else {
            return isCancelled() ? .cancelled : .missed("no video started playing")
        }
        app = host.frontmostApp() ?? app
        dirty = true
        return .done(output: "playing \(video.watchURL.absoluteString)")
    }

    private func media(_ step: ActionStep) -> ActionStepOutcome {
        guard case .system(let action, _) = step else { return .done() }
        switch host.mediaControl(action == "media_play" ? .play : .pause) {
        case .verified: return .done()
        case .misdirected: return .stopped("another app's playback changed")
        case .unavailable:
            let result = host.runTool(step, isCancelled: isCancelled)
            return result.ok ? .done() : .missed(result.detail)
        }
    }

    /// Page and document text. A page that was only just opened gets time to
    /// arrive; an app that offers no text is read off the screen.
    private func read(_ step: ActionStep) -> ActionStepOutcome {
        var result = host.runTool(step, isCancelled: isCancelled)
        if openedPage != nil, step != .readDocument {
            _ = wait(Wait.page) {
                if let text = result.output, text.count > 200 { return true }
                host.sleep(ms: 300)
                result = host.runTool(step, isCancelled: isCancelled)
                return false
            }
            openedPage = nil
        }
        if let text = result.output, !text.isEmpty {
            note(text, from: step == .readDocument ? "" : site)
            return .done(output: text)
        }
        look()
        let text = refs.text
        guard !text.isEmpty else { return .missed(result.detail) }
        return .done(output: text)
    }

    // MARK: Bookkeeping

    /// Why the last press may have done nothing, after giving a slow app
    /// (Chromium answers a press late) time to show that it did.
    func doubt() -> String? {
        guard let unconfirmed else { return nil }
        let before = refs.fingerprint
        let changed = wait(Wait.sent) {
            look()
            return refs.fingerprint != before
        }
        return changed ? nil : unconfirmed
    }

    /// Moves a background window in front and finds the same control there.
    /// Returns why it could not, or nil.
    private func bringForward(_ step: ActionStep, _ control: inout ActionUIElement?) -> ActionStepOutcome? {
        let name = app?.name ?? "the app"
        let window = host.actionWindow()?.windowID
        guard host.takeForeground(), let target = app,
              wait(Wait.app, for: { host.frontmostApp()?.bundleID == target.bundleID })
        else { return .stopped("could not bring \(name) to the front") }
        dirty = true
        // The app comes forward with the window it likes, maybe another draft.
        guard window == nil || wait(Wait.focus, for: { host.actionWindow()?.windowID == window }) else {
            return .missed("\(name) came forward with another window")
        }
        look()
        guard control != nil, let wanted = step.target else { return nil }
        guard case .success(let again) = resolve(wanted, editable: step.typesText) else {
            return .missed("\(wanted.shown) is gone")
        }
        control = again
        return nil
    }

    private func settle() {
        host.sleep(ms: Wait.settleMs)
        dirty = true
    }

    private func remember(_ text: String, in field: ActionTouch) {
        // A search is not a message waiting to go out.
        guard isLine(field) || !ActionSafetyGate.isLookup(role: field.role, label: field.label) else {
            lookup += text
            return
        }
        // More text in the same field continues it.
        draft += draft.isEmpty || draft.hasSuffix("\n") || isLine(field) || field == draftField ? text : " " + text
        draftField = field
        lastText = draft
    }

    private func isLine(_ field: ActionTouch) -> Bool {
        ActionSafetyGate.isShell(app?.bundleID ?? "", field: field.label)
    }

    private func clearDraft() {
        draft = ""
        lookup = ""
        draftField = nil
    }

    private func forgetDraft() {
        clearDraft()
        openedPage = nil
        unconfirmed = nil
        dirty = true
    }

    /// Keep what was read, so a link can be checked for carrying it off.
    func note(_ text: String?, from site: String = "") {
        guard let text, !text.isEmpty else { return }
        seen.append((site, String(text.suffix(80_000))))
        if seen.count > 40 { seen.removeFirst() }
    }

    private func textSeen(outside url: URL?) -> String {
        let site = url?.host?.lowercased() ?? ""
        return seen.filter { $0.site.isEmpty || $0.site != site }.map(\.text).joined(separator: "\n")
    }

    private var site: String {
        URL(string: host.frontmostPageURL() ?? "")?.host?.lowercased() ?? ""
    }

    /// What the planner sees next. Waits for the window to stop moving, so a
    /// page still drawing is not described half done.
    func observe() -> [String: Any] {
        app = host.frontmostApp() ?? app
        look()
        for _ in 0..<4 where !isCancelled() {
            let before = refs.fingerprint
            host.sleep(ms: 120)
            look()
            if refs.fingerprint == before { break }
        }
        note(refs.text, from: site)
        let (tree, diff) = refs.read()
        var screen: [String: Any] = [
            "app": app?.name ?? "",
            "window": refs.snapshot?.windowTitle ?? host.frontmostWindowTitle() ?? "",
            "url": host.frontmostPageURL() ?? "",
            "focused": focusedLine(),
            "tree": tree,
        ]
        if let diff { screen["tree_diff"] = diff }
        return screen
    }

    private func focusedLine() -> String {
        guard let role = host.focusedElementRole() else { return "" }
        let label = host.focusedElementLabel() ?? ""
        return ActionSafetyGate.isEditable(role) || !label.isEmpty
            ? "\(ActionUIRefs.role(role)) \"\(ActionStep.clip(label, 100))\"" : ""
    }

    var window: ActionWindowIdentity? { host.actionWindow() }
    var front: (name: String, bundleID: String)? { app }
}
