import Foundation

/// The gate's answer for one step.
enum ActionVerdict: Equatable {
    case allow
    /// Ask first: Return runs it, Esc ends the action.
    case hold(ActionHold)
    /// Never, whoever asks.
    case deny(String)
}

/// One step waiting for the user's Return.
struct ActionHold: Equatable {
    enum Kind: String {
        case send, delete, pay, account, grant, shell, link
    }

    let kind: Kind
    /// "Send this in Slack?"
    let title: String
    /// What exactly: the message, the command, the link.
    let detail: String
    var reason = ""

    /// The most text the card shows, counting wide letters twice.
    static let room = 560

    /// The text on one line, with nothing in it that hides: a line break shows,
    /// and characters that reorder or vanish are replaced.
    static func visible(_ text: String) -> String {
        var line = String.UnicodeScalarView()
        for scalar in text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            switch scalar.value {
            case 10, 13, 0x2028, 0x2029: line.append(contentsOf: " ↵ ".unicodeScalars)
            case 9: line.append(" ")
            case ..<32, 127...159, 0x061C, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF,
                 0xE0000...0xE007F: line.append("\u{FFFD}")
            default: line.append(scalar)
            }
        }
        return String(line)
    }

    static func width(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) {
            $0 + (!$1.isASCII || (65...90).contains($1.value) || "mw@%".unicodeScalars.contains($1) ? 2 : 1)
        }
    }

    /// All of it, or nil when the card cannot show it all.
    static func whole(_ text: String) -> String? {
        let line = visible(text)
        return width(line) <= room ? line : nil
    }

    /// A message may be longer than the card: it is also in its own window.
    /// Both ends show, and how much is missing.
    static func ends(_ text: String) -> String {
        let line = visible(text)
        guard width(line) > room - 100 else { return line }
        let head = line.prefix(170), tail = line.suffix(60)
        return "\(head) [… \(line.count - head.count - tail.count) more characters …] \(tail)"
    }
}

/// What is in front of the user as a step is about to run. Read locally, never
/// asked of a model.
struct ActionScene: Equatable {
    var appName = ""
    var bundleID = ""
    var windowTitle = ""
    var focusedRole = ""
    var focusedLabel = ""
    /// Words of an open sheet or dialog, "" when there is none.
    var dialogText = ""
    /// Text this action typed and has not committed yet.
    var draft = ""
    /// What a paste would type.
    var clipboard = ""
    /// Everything read off the screen or out of a file during this action,
    /// except from the site a link goes back to.
    var screenText = ""
    /// What Return would submit from a search or address field: the text it
    /// shows, and what this action put there if that is not showing. Nil when
    /// nothing can be read.
    var entered: [String]? = []
    /// What the user said.
    var command = ""

    var category: ModeCategory? { ModeCategory.category(forBundleID: bundleID) }
}

/// The control a step resolved to.
struct ActionTouch: Equatable {
    let role: String
    let label: String
}

/// Decides, in microseconds and without a model, whether a step may run, needs
/// the user's Return first, or never runs.
///
/// It is the only thing between a plan and the machine, so it reads facts, not
/// the plan's own story: the label of the control that will be pressed, where
/// the keyboard focus is, which app is in front.
///
///     press "Send"                       hold
///     Return in Slack's composer         hold
///     Return in Slack's ⌘K search        allow
///     run_command "git push"             hold
///     anything inside 1Password          deny
enum ActionSafetyGate {
    static func judge(_ step: ActionStep, touching control: ActionTouch? = nil,
                      in scene: ActionScene) -> ActionVerdict {
        if step.actsOnFrontApp || step == .clipboardRead || step == .readDocument,
           isVault(scene.bundleID) {
            return .deny("Velora does not work inside password managers")
        }
        switch step {
        case .press:
            return press(control, in: scene)
        case .set(_, let state):
            return set(control, state, in: scene)
        case .menu where step.pastes:
            return type(scene.clipboard, into: nil, in: scene)
        case .menu(let path):
            return menu(path, in: scene)
        case .typeText(let text, _, _):
            return type(text, into: control, in: scene)
        case .key where step.pastes:
            return type(scene.clipboard, into: nil, in: scene)
        case .key where step.pressesReturn && !isReturnKey(step):
            return commit(withModifier: false, in: scene)
        case .key(let name, let mods, _):
            return key(name, mods, in: scene)
        case .openURL(let url):
            return link(url, in: scene)
        case .browser("new_tab", let target?):
            return URL(string: target).map { link($0, in: scene) } ?? .allow
        case .system("open_path", let path?):
            return runsWhenOpened(path)
                ? hold(.shell, "Open this program?", path) : .allow
        case .finder(.trash(let path)):
            return hold(.delete, "Move this to the Trash?", path)
        case .finder(.rename(let path, let name)):
            return move(path, to: (path as NSString).deletingLastPathComponent, as: name)
        case .finder(.move(let path, let folder)):
            return move(path, to: folder, as: (path as NSString).lastPathComponent)
        case .runCommand(let command, let folder):
            return ActionShellPolicy.judge(command, in: folder)
        case .codingAgent(let action, let agent, let path, let prompt) where action == "start" || action == "prompt":
            let place = path.map { " · in \($0)" } ?? ""
            guard let shown = ActionHold.whole((prompt ?? "Start a session") + place) else {
                return .deny("the instructions are too long to show you before they go")
            }
            return hold(.shell, "Hand this to \(agent ?? "your coding agent")?", shown)
        case .window("close", _), .openApp, .browser, .system, .finder, .window, .find, .expect,
             .scroll, .pause, .playYouTube, .clipboardWrite, .clipboardRead, .readDocument,
             .findFiles, .note, .reminder, .event, .calendar, .answer, .codingAgent:
            return .allow
        }
    }

    // MARK: Controls

    private static func press(_ control: ActionTouch?, in scene: ActionScene) -> ActionVerdict {
        guard let control else { return .allow }
        if isEditable(control.role) { return .allow }  // only takes focus
        if let kind = danger(control, in: scene) {
            return hold(kind, question(kind, in: scene), detail(control.label, in: scene))
        }
        let label = fold(control.label)
        // Its words are harmless, but the dialog it answers is not.
        if affirmatives.contains(label), let kind = kinds(in: scene.dialogText).first {
            return hold(kind, "Answer “\(control.label)”?", ActionStep.clip(scene.dialogText, 160))
        }
        if commitsDraft.contains(label), !scene.draft.isEmpty {
            return hold(.send, question(.send, in: scene), detail(control.label, in: scene))
        }
        return securityPane(in: scene, touching: control) ?? .allow
    }

    private static func set(_ control: ActionTouch?, _ state: ActionUISetState,
                            in scene: ActionScene) -> ActionVerdict {
        guard state.isToggle, let control else { return .allow }  // selecting a row is navigation
        if let kind = kinds(in: control.label).first {
            return hold(kind, "Turn \(state.rawValue) “\(control.label)”?", scene.windowTitle)
        }
        return securityPane(in: scene, touching: control) ?? .allow
    }

    private static func menu(_ path: [String], in scene: ActionScene) -> ActionVerdict {
        let item = path.last ?? ""
        let quits = words(item).first == "quit"
        if quits { return spokenQuit(scene) ? .allow : hold(.account, "Quit \(scene.appName)?", "") }
        guard let kind = kinds(in: item).first else { return .allow }
        return hold(kind, question(kind, in: scene), path.joined(separator: " → "))
    }

    /// Settings panes where one switch can hand over the Mac.
    private static func securityPane(in scene: ActionScene, touching control: ActionTouch) -> ActionVerdict? {
        // Plain buttons there are mostly navigation ("Camera").
        let changes = ["AXCheckBox", "AXSwitch", "AXPopUpButton", "AXRadioButton"].contains(control.role)
            || ["add", "+", "turn on", "turn off", "change"].contains { fold(control.label).hasPrefix($0) }
        guard scene.bundleID == "com.apple.systempreferences", changes,
              securityPanes.contains(where: { fold(scene.windowTitle).contains($0) }) else { return nil }
        return hold(.grant, "Change \(scene.windowTitle)?", control.label)
    }

    /// The dangerous thing a control does, judged by its words. A button may
    /// carry them anywhere ("Delete chat with Priya"). Rows, links and text
    /// also hold other people's sentences ("Can you send the file?"), so there
    /// only a short label counts, and nouns ("Trash", "Orders") never do.
    private static func danger(_ control: ActionTouch, in scene: ActionScene) -> ActionHold.Kind? {
        let label = fold(control.label)
        if grants.contains(label) { return .grant }
        let isButton = ["AXButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox",
                        "AXRadioButton", "AXSwitch"].contains(control.role)
        let said = words(control.label)
        if !isButton {
            guard said.count <= 4 else { return nil }
            return kinds(in: control.label, ignoring: nouns).first
        }
        return kinds(in: control.label).first
    }

    // MARK: Keyboard

    private static func type(_ text: String, into control: ActionTouch?, in scene: ActionScene) -> ActionVerdict {
        let field = control?.label ?? scene.focusedLabel
        let role = control?.role ?? scene.focusedRole
        if role == "AXSecureTextField" || secretFields.contains(where: { fold(field).contains($0) }) {
            return .deny("Velora does not fill in passwords or card details")
        }
        // A command palette runs what is typed into it ("Git: Push").
        if role != "AXTextArea", fold(field).contains("command") || (scene.category == .code && text.hasPrefix(">")),
           let kind = kinds(in: text).first {
            return hold(kind, "Run this command in \(scene.appName)?", ActionHold.ends(text))
        }
        guard isShell(scene.bundleID, field: field) else { return .allow }
        let line = scene.draft + text
        // A line break runs the line, and a tab may complete it to another.
        if text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
            return runs(line, shown: ActionHold.whole(line), in: scene)
        }
        return ActionShellPolicy.never(line).map { .deny($0) } ?? .allow
    }

    /// Where a typed line is a command. An editor with a terminal inside does
    /// not always say which of the two has the keyboard.
    static func isShell(_ bundleID: String, field: String) -> Bool {
        switch ModeCategory.category(forBundleID: bundleID) {
        case .terminal: return true
        case .code:
            let field = fold(field)
            return field.contains("terminal") || (field.isEmpty && !plainEditors.contains(bundleID))
        default: return false
        }
    }

    private static let plainEditors: Set<String> = [
        "com.apple.dt.Xcode", "com.sublimetext.3", "com.sublimetext.4", "com.barebones.bbedit",
        "com.coteditor.CotEditor", "com.macromates.TextMate",
    ]
    /// ⌃-keys that only move around or edit the line.
    private static let lineEditing: Set<String> = ["a", "b", "e", "f", "k", "l", "n", "p", "r", "u", "w"]

    private static func isReturnKey(_ step: ActionStep) -> Bool {
        guard case .key(let name, _, _) = step else { return false }
        return name == "return" || name == "enter"
    }

    private static func key(_ name: String, _ mods: [String], in scene: ActionScene) -> ActionVerdict {
        let has = Set(mods)
        switch name {
        case "return", "enter":
            return commit(withModifier: !has.isDisjoint(with: ["cmd", "control"]), in: scene)
        case "space" where has.isEmpty:
            // Space presses the focused control.
            return press(isEditable(scene.focusedRole) ? nil
                : ActionTouch(role: scene.focusedRole, label: scene.focusedLabel), in: scene)
        case "delete", "forward_delete":
            let editing = isEditable(scene.focusedRole)
            if editing && !has.isSuperset(of: ["cmd", "shift"]) { return .allow }
            return hold(.delete, "Delete the selection in \(scene.appName)?", scene.windowTitle)
        case "q" where has.contains("cmd"):
            if has == ["cmd"], spokenQuit(scene) { return .allow }
            if has == ["cmd", "control"] { return .allow }  // locks the screen
            return hold(.account, has.contains("shift") ? "Log out of this Mac?" : "Quit \(scene.appName)?", "")
        case "d" where has == ["cmd", "shift"] && scene.category == .email:
            return hold(.send, question(.send, in: scene), detail("", in: scene))
        case "3" where has == ["shift"] && scene.category == .browser && !isEditable(scene.focusedRole):
            return hold(.delete, "Delete the selection in \(scene.appName)?", scene.windowTitle)  // Gmail's #
        // ⌥A runs the line in zsh, and so does Esc followed by A.
        case _ where (!has.isDisjoint(with: ["control", "option"]) || name == "escape")
            && !(has == ["control"] && lineEditing.contains(name)) && !["left", "right", "up", "down"].contains(name)
            && isShell(scene.bundleID, field: scene.focusedLabel):
            let keys = (mods.map { ["control": "⌃", "option": "⌥", "shift": "⇧", "cmd": "⌘"][$0] ?? "" } + [name.capitalized])
            return hold(.shell, "Press \(keys.joined()) in \(scene.appName)?", scene.windowTitle)
        case _ where runsCode(name, has, in: scene):
            return hold(.shell, question(.shell, in: scene), detail("", in: scene))
        default:
            return .allow
        }
    }

    /// F5, ⌘R, ⌃R, ⌘B: run or build what is open in an editor.
    private static func runsCode(_ name: String, _ has: Set<String>, in scene: ActionScene) -> Bool {
        guard scene.category == .code || scriptEditors.contains(scene.bundleID) else { return false }
        return (name.count > 1 && name.hasPrefix("f") && Int(name.dropFirst()) != nil)
            || (["r", "b"].contains(name) && !has.isDisjoint(with: ["cmd", "control"]))
    }

    private static let scriptEditors: Set<String> = [
        "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts",
    ]

    /// Return: starts a new line, opens the highlighted result, or sends.
    private static func commit(withModifier: Bool, in scene: ActionScene) -> ActionVerdict {
        if let kind = kinds(in: scene.dialogText).first {
            return hold(kind, "Confirm this?", ActionStep.clip(scene.dialogText, 160))
        }
        let editing = isEditable(scene.focusedRole)
        if !editing, !scene.focusedRole.isEmpty {
            // Return presses a focused button.
            let focused = ActionTouch(role: scene.focusedRole, label: scene.focusedLabel)
            if case .hold(let held) = press(focused, in: scene) { return .hold(held) }
        }
        // A terminal running `find` can be called "find": only a real search
        // box is one there.
        let isShell = isShell(scene.bundleID, field: scene.focusedLabel)
        if !withModifier, !isShell || scene.focusedRole != "AXTextArea",
           isLookup(role: scene.focusedRole, label: scene.focusedLabel) { return lookUp(in: scene) }

        let sends = hold(.send, question(.send, in: scene), detail("", in: scene))
        let hasDraft = !scene.draft.isEmpty
        if isShell { return runs(scene.draft, shown: ActionHold.ends(scene.draft), in: scene) }
        switch scene.category {
        case .terminal:
            return sends  // always a shell, handled above
        case .chat, .email:
            // No field focused and nothing typed: Return opens the row.
            return editing || hasDraft || withModifier ? sends : .allow
        case .browser:
            // A page can be a chat, a form or a checkout.
            return editing || hasDraft ? sends : .allow
        case .notes, .code, nil:
            guard hasDraft else { return .allow }
            // A new line in a document; a message in anything that says so,
            // and in the text box of an app Velora does not know.
            let isComposer = !Set(words(scene.focusedLabel)).isDisjoint(with: composerWords)
                || (scene.category == nil && scene.focusedRole != "AXTextField"
                    && scene.focusedRole != "AXComboBox")
            return withModifier || isComposer ? sends : .allow
        }
    }

    /// Return in a search or address field. A browser may open a link with it,
    /// and then it is judged as one.
    private static func lookUp(in scene: ActionScene) -> ActionVerdict {
        let isBar = scene.category == .browser || (scene.category == nil
            && !Set(words(scene.focusedLabel)).isDisjoint(with: ["address", "url", "website"]))
        guard isBar else { return .allow }
        guard let entered = scene.entered else { return hold(.link, "Open what is in the address bar?", scene.windowTitle) }
        return entered.map { typedLink($0, in: scene) }.first { $0 != .allow } ?? .allow
    }

    /// A line in a terminal always asks. Velora knows what it typed, not what
    /// else is on the line: history, a split pane, what the user left there.
    /// `run_command` is the way to run something safe unasked.
    private static func runs(_ line: String, shown: String?, in scene: ActionScene) -> ActionVerdict {
        if let reason = ActionShellPolicy.never(line) { return .deny(reason) }
        guard let shown else { return .deny("the command is too long to show you before it runs") }
        return hold(.shell, "Run what is on the line in \(scene.appName)?",
                    shown.isEmpty ? scene.windowTitle : "Velora typed “\(shown)”")
    }

    // MARK: Links

    private static let openSchemes: Set<String> = [
        "http", "https", "mailto", "slack", "spotify", "notion", "linear", "discord", "zoommtg",
        "tg", "whatsapp", "notes", "reminders", "calshow", "x-apple.systempreferences", "maps",
        "music", "message",
    ]
    private static let scriptSchemes: Set<String> = [
        "javascript", "data", "file", "applescript", "vbscript", "about", "chrome", "view-source",
        "x-apple-helpbook", "ssh", "telnet",
    ]
    /// Searches here show the query to the search engine, not to whoever wrote
    /// the page. Exact sites and paths: `google.evil.com` is not Google, and a
    /// Google Form sends its answers to its author.
    private static let searchPages: [(sites: Set<String>, path: String)] = [
        (["google.com", "google.co.uk", "google.co.in", "google.de", "google.fr", "google.ca", "google.es",
          "google.it", "google.com.au", "google.co.jp", "google.com.br"], "/search"),
        (["google.com"], "/maps"),
        (["bing.com", "kagi.com", "perplexity.ai", "github.com"], "/search"),
        (["duckduckgo.com", "maps.apple.com"], "/"),  // and nothing below it: /l/ forwards elsewhere
        (["youtube.com"], "/results"),
        (["en.wikipedia.org", "wikipedia.org"], "/w"),
        (["en.wikipedia.org", "wikipedia.org"], "/wiki"),
        (["amazon.com", "amazon.co.uk", "amazon.in", "amazon.de", "amazon.fr", "amazon.ca", "amazon.es",
          "amazon.it", "amazon.com.au", "amazon.co.jp", "amazon.com.br"], "/s"),
    ]

    /// An open link is also a way out: a page that talks the planner into
    /// opening `evil.com/?q=<your email>` has read the user's screen.
    private static func link(_ url: URL, in scene: ActionScene) -> ActionVerdict {
        let scheme = url.scheme?.lowercased() ?? ""
        if scriptSchemes.contains(scheme) { return .deny("Velora does not open \(scheme): links") }
        guard openSchemes.contains(scheme) else {
            return hold(.link, "Open this link?", ActionHold.ends(url.absoluteString))
        }
        guard scheme == "http" || scheme == "https" else { return .allow }
        let host = url.host?.lowercased() ?? ""
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = url.path.isEmpty ? "/" : url.path
        if !path.contains(".."), searchPages.contains(where: {
            $0.sites.contains(site) && (path == $0.path || ($0.path != "/" && path.hasPrefix($0.path + "/")))
        }) { return .allow }

        let address = url.absoluteString
        let payload = address.range(of: host, options: .caseInsensitive)
            .map { String(address[$0.upperBound...]) } ?? address
        // Encoded twice, or not as text: nothing here can say what it carries.
        guard url.user == nil, let text = payload.removingPercentEncoding, text.removingPercentEncoding == text else {
            return hold(.link, "Open this link?", ActionHold.ends(address))
        }
        let front = site.split(separator: ".").dropLast(2).map(String.init)
        return payload.count > 300 || carriesScreen(text, host: front, in: scene)
            ? hold(.link, leakQuestion, ActionHold.ends(address)) : .allow
    }

    /// Return on what was typed into a browser's bar: a link, or words that go
    /// to its search engine.
    private static func typedLink(_ typed: String, in scene: ActionScene) -> ActionVerdict {
        let scheme = typed.prefix { $0 != ":" }.filter { !$0.isWhitespace }.lowercased()
        if typed.contains(":"), scriptSchemes.contains(scheme) { return .deny("Velora does not open \(scheme): links") }
        guard looksLikeAddress(typed) else { return .allow }
        if let url = address(in: typed) { return link(url, in: scene) }
        return carriesScreen(typed, host: [], in: scene) ? hold(.link, leakQuestion, ActionHold.ends(typed)) : .allow
    }

    /// The link a browser would make of typed text, if it is one.
    static func address(in typed: String) -> URL? {
        guard looksLikeAddress(typed) else { return nil }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) != nil
        return URL(string: hasScheme ? text : "https://" + text)
    }

    /// Some word has a mark inside it that addresses have. Browsers also take
    /// the full-width dots for one.
    private static func looksLikeAddress(_ text: String) -> Bool {
        text.range(of: #"\S[/?#:.。｡．]\S"#, options: .regularExpression) != nil
    }

    private static let leakQuestion = "Open a link with text from your screen?"

    /// Whether a link takes something along that was on screen and that the
    /// user did not say. `host` is the part in front of the site's own name:
    /// `himesh.88412.evil.com` carries as much as a query does.
    private static func carriesScreen(_ path: String, host: [String], in scene: ActionScene) -> Bool {
        let hostSpeaks = host.count > 1 || host.contains { $0.contains(where: \.isNumber) }
        let text = hostSpeaks ? path + " " + host.joined(separator: " ") : path
        let said = Set(words(scene.command))
        let seen = Set(words(scene.screenText))
        let carried = Set(words(text)).filter { $0.count >= 3 && !said.contains($0) && seen.contains($0) }
        // A stray short word matches by chance. A number, an address, two
        // longer words or a block of code does not.
        if carried.contains(where: { $0.contains(where: \.isNumber) })
            || (text.contains("@") && !carried.isEmpty)
            || carried.filter({ $0.count >= 5 }).count >= 2
            || words(text).contains(where: { $0.count >= 20 }) { return true }
        // Nor does one rare word, however the link cuts it up.
        let spelled = words(host.joined(separator: " ") + " " + path).joined()
        let spoken = words(scene.command).joined()
        return rareWords(in: scene.screenText).contains { spelled.contains($0) && !spoken.contains($0) }
    }

    /// Words that say what was on screen, whole and in the parts their capitals
    /// mark: `ProjectNightingale` and `Nightingale`.
    private static func rareWords(in text: String) -> Set<String> {
        var found: Set<String> = []
        for word in Set(text.split { !$0.isLetter && !$0.isNumber }) where word.count >= 6 {
            var parts = [""]
            for letter in word {
                if letter.isUppercase, parts.last!.last?.isUppercase == false { parts.append("") }
                parts[parts.count - 1].append(letter)
            }
            found.formUnion((parts + [String(word)]).map(fold))
        }
        return found.filter { $0.count >= 6 && !siteWords.contains($0) }
    }

    /// Words of six letters and more that are in links and on screens
    /// everywhere, so one of them in both means nothing.
    private static let siteWords: Set<String> = Set("""
        account accounts activity address analytics android archive archives article articles assets
        billing bookmark bookmarks browse browser calendar calendars careers categories category change
        changelog channel channels checkout client cloud collection collections comment comments community
        company compare computer connect console contact contacts content create customer customers dashboard
        default delete desktop detail details developer developers device devices discover discussions display
        document documentation documents domain download downloads drafts dropbox english events example examples
        explore export extensions favorites feature features feedback figma filter filters folder folders
        following follow forums gallery general github gmail google groups guides health history import inbox
        insights install integrations internal invite invoices issues journal keyboard language latest launch
        learning library license linkedin listing location manage market marketplace media member members menu
        message messages mobile month monthly movies network newest newsletter notebook notebooks notification
        notifications number office online options orders organization overview owner package packages people
        permissions personal photos platform playlist playlists plugin plugins podcast podcasts policy popular
        premium preview pricing primary privacy private problem problems product products profile profiles
        project projects public published question questions reading recent recents reference register release
        releases report reports repositories repository request requests research resource resources result
        results review reviews safari schedule screen search section security select server service services
        session sessions setting settings shared sharing shopping signin signup simple software source sources
        spotify standard starred status stories subscription subscriptions summary support switch system
        systems target template templates terminal themes thread threads ticket tickets timeline toggle topics
        tracking translate trending tutorial tutorials twitter update updates upload version versions videos
        viewer visual watching weather website weekly welcome whatsapp widget widgets window windows workflow
        workflows workspace workspaces yesterday youtube
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // MARK: Files

    /// Into a system folder counts as much as out of one: a file moved to
    /// `~/Library/LaunchAgents` or renamed `.zshenv` runs by itself later.
    private static func move(_ path: String, to folder: String, as name: String) -> ActionVerdict {
        let place = (folder as NSString).appendingPathComponent(name)
        guard isSystemFile(path) || isSystemFile(place) else { return .allow }
        guard let shown = ActionHold.whole("\(path) → \(place)") else { return .deny("the file name is too long to show you") }
        return hold(.delete, "Change a hidden or system file?", shown)
    }

    /// Files that apps and the Mac itself depend on: `~/.zshrc`, `~/Library`.
    private static func isSystemFile(_ path: String) -> Bool {
        let parts = (path as NSString).standardizingPath.lowercased().split(separator: "/")
        return parts.contains { $0.hasPrefix(".") || $0 == "library" }
            || ["system", "applications", "usr", "bin", "sbin", "etc", "opt", "private"]
                .contains(parts.first.map(String.init) ?? "")
    }

    /// Opening it starts it: an app, an installer, or any executable file.
    private static func runsWhenOpened(_ path: String) -> Bool {
        let file = ((path as NSString).expandingTildeInPath as NSString).resolvingSymlinksInPath
        let types: Set<String> = [
            "command", "tool", "sh", "zsh", "bash", "csh", "tcsh", "ksh", "fish", "app", "scpt", "scptd",
            "applescript", "workflow", "shortcut", "pkg", "mpkg", "dmg", "terminal", "jar", "py", "rb", "pl",
            "action", "prefpane", "mobileconfig", "fileloc", "inetloc", "webloc", "url",
        ]
        var isFolder: ObjCBool = false
        return types.contains((path as NSString).pathExtension.lowercased())
            || types.contains((file as NSString).pathExtension.lowercased())
            || (FileManager.default.fileExists(atPath: file, isDirectory: &isFolder) && !isFolder.boolValue
                && FileManager.default.isExecutableFile(atPath: file))
    }

    // MARK: Words

    private static let sendWords: Set<String> = [
        "send", "submit", "post", "publish", "tweet", "repost", "forward", "invite", "push", "merge", "deploy", "enviar",
        "publicar", "envoyer", "publier", "senden", "abschicken", "absenden", "invia", "inviare",
        "verzenden", "skicka",
    ]
    private static let deleteWords: Set<String> = [
        "delete", "remove", "erase", "discard", "trash", "wipe", "reset", "uninstall", "eliminar",
        "borrar", "supprimer", "effacer", "loschen", "loeschen", "entfernen", "excluir", "apagar",
        "elimina", "eliminare", "cancella", "verwijderen",
    ]
    private static let payWords: Set<String> = [
        "pay", "buy", "purchase", "checkout", "order", "transfer", "withdraw", "donate", "subscribe",
        "pagar", "comprar", "payer", "acheter", "bezahlen", "kaufen", "paga", "pagare", "betalen", "kopen",
    ]
    /// "Run Selected Text" hands an editor's text to a terminal.
    private static let runWords: Set<String> = ["run", "execute", "evaluate", "debug", "debugging"]
    private static let accountWords: Set<String> = [
        "logout", "signout", "logoff", "deactivate", "unsubscribe", "restart", "shutdown",
        "cerrarsesion", "deconnecter", "abmelden", "afmelden", "uitloggen",
    ]
    /// Scripts the word splitter cannot tokenize; matched anywhere in a label.
    private static let unsplit: [(ActionHold.Kind, [String])] = [
        (.send, ["送信", "送出", "发送", "發送", "보내기", "전송", "отправить", "भेजें", "إرسال", "שלח", "ส่ง", "αποστολή"]),
        (.delete, ["削除", "删除", "刪除", "삭제", "удалить", "видалити", "हटाएं", "حذف", "מחק", "ลบ", "διαγραφή"]),
        (.pay, ["支払", "支付", "결제", "оплатить"]),
        (.account, ["ログアウト", "退出登录", "로그아웃", "выйти"]),
    ]
    private static let nouns: Set<String> = ["trash", "order", "post", "transfer", "forward", "reset", "push", "merge", "run"]
    private static let grants: Set<String> = [
        "allow", "always allow", "allow once", "allow while using app", "allow access", "allow anyway",
        "grant", "grant access", "authorize", "approve", "trust", "open anyway", "install",
        "install profile", "confirm", "agree", "accept", "enable",
    ]
    private static let affirmatives: Set<String> = [
        "ok", "yes", "continue", "proceed", "next", "done", "save", "replace", "dont save", "don't save",
    ]
    private static let commitsDraft: Set<String> = [
        "reply", "share", "comment", "save", "done", "add comment", "update", "create",
    ]
    private static let composerWords: Set<String> = [
        "message", "reply", "comment", "chat", "compose", "ask", "prompt", "tweet", "post",
    ]
    private static let secretFields = [
        "password", "passcode", "passphrase", "one-time code", "verification code", "cvv", "cvc",
        "security code", "card number", "social security", "recovery key", "seed phrase",
    ]
    private static let securityPanes = [
        "privacy & security", "password", "touch id", "filevault", "users & groups", "login items",
        "sharing", "profiles", "firewall", "apple account",
    ]
    private static let vaults: Set<String> = [
        "com.apple.keychainaccess", "com.apple.passwords", "com.1password.1password",
        "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.lastpass.lastpassmacdesktop",
        "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc", "me.proton.pass.electron",
        "com.apple.securityagent", "com.apple.loginwindow",
    ]

    static func isVault(_ bundleID: String) -> Bool { vaults.contains(bundleID.lowercased()) }

    static func isEditable(_ role: String) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"].contains(role)
    }

    /// A field whose Return looks something up or moves on, and sends nothing.
    /// Composers are named after people and channels ("Message #search-infra"),
    /// so the word has to lead the name, and a text area has to say only that.
    static func isLookup(role: String, label: String) -> Bool {
        if role == "AXSearchField" { return true }
        guard isEditable(role) else { return false }
        let field = fold(label)
        if ["to", "to:", "cc", "cc:", "bcc", "bcc:", "subject", "subject:", "recipients"].contains(field) { return true }
        let said = words(label)
        guard let first = said.first else { return false }
        if role == "AXTextArea" { return lookups.contains(first) && said.allSatisfy(lookupPhrase.contains) }
        return lookups.contains(first)
            || ["go to", "switch to", "type a command", "smart search"].contains { field.hasPrefix($0) }
    }

    private static let lookups: Set<String> = ["search", "find", "filter", "query", "address", "url", "jump", "location"]
    private static let lookupPhrase: Set<String> = lookups.union([
        "the", "web", "google", "youtube", "amazon", "github", "wikipedia", "for", "or", "and", "a", "to", "in",
        "on", "this", "page", "files", "results", "type", "enter", "bar", "box", "field", "command",
    ])

    private static func kinds(in text: String, ignoring: Set<String> = []) -> [ActionHold.Kind] {
        guard !text.isEmpty else { return [] }
        let said = words(text)
        // "Log out" and "sign out" are one word in the lists above.
        let tokens = Set(said + zip(said, said.dropFirst()).map { $0 + $1 }).subtracting(ignoring)
        let folded = fold(text)
        let lists: [(ActionHold.Kind, Set<String>)] = [
            (.pay, payWords), (.delete, deleteWords), (.send, sendWords), (.account, accountWords),
            (.shell, runWords)]
        return lists.filter { !tokens.isDisjoint(with: $0.1) }.map(\.0)
            + unsplit.filter { $0.1.contains { folded.contains(fold($0)) } }.map(\.0)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil)
            .lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func words(_ text: String) -> [String] {
        fold(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func spokenQuit(_ scene: ActionScene) -> Bool {
        !Set(words(scene.command)).isDisjoint(with: ["quit", "close", "exit"])
    }

    // MARK: Asking

    private static func hold(_ kind: ActionHold.Kind, _ title: String, _ detail: String) -> ActionVerdict {
        .hold(ActionHold(kind: kind, title: title, detail: detail))
    }

    private static func question(_ kind: ActionHold.Kind, in scene: ActionScene) -> String {
        let place = scene.appName.isEmpty ? "" : " in \(scene.appName)"
        switch kind {
        case .send: return scene.draft.isEmpty ? "Send\(place)?" : "Send this\(place)?"
        case .delete: return "Delete\(place)?"
        case .pay: return "Pay or order\(place)?"
        case .account: return "Do this\(place)?"
        case .grant: return "Allow this\(place)?"
        case .shell: return "Run this\(place)?"
        case .link: return "Open this link?"
        }
    }

    /// The words that will go out and where: “I'm late” · Priya Sharma.
    private static func detail(_ label: String, in scene: ActionScene) -> String {
        // "Priya (DM) - Acme - Slack": the question already names Slack.
        var place = scene.windowTitle
        for mark in [" - ", " – ", " — ", " | "] where place.hasSuffix(mark + scene.appName) {
            place.removeLast(mark.count + scene.appName.count)
        }
        let parts = [
            scene.draft.isEmpty ? (label.isEmpty ? "" : "“\(ActionStep.clip(label, 80))”")
                : "“\(ActionHold.ends(scene.draft))”",
            ActionStep.clip(place, 60),
        ]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
