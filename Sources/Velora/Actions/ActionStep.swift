import CoreGraphics
import Foundation

/// One control the planner points at: a ref from the last screen it read
/// (`@e12`), or a visible name for something that is not on screen yet.
struct ActionTarget: Equatable {
    var ref: String?
    var label: String?

    var shown: String { label.map { "“\($0)”" } ?? ref ?? "the focused field" }
}

enum ActionFinderCommand: Equatable {
    case selection
    case rename(path: String, name: String)
    case move(path: String, to: String)
    case newFolder(path: String, name: String)
    case trash(path: String)
}

/// Everything Action Mode can do, one case per line the planner may write.
///
/// `decode` is the only validator. It checks shape: a known verb, the fields
/// it needs, sane bounds. Whether a well-formed step may run right now is
/// `ActionSafetyGate`'s question.
enum ActionStep: Equatable {
    case openApp(String)
    case openURL(URL)
    case press(ActionTarget)
    case typeText(String, into: ActionTarget?, replace: Bool)
    case key(name: String, mods: [String], times: Int)
    case set(ActionTarget, ActionUISetState)
    case menu([String])
    case find(String)
    case expect(String, timeoutMs: Int)
    case scroll(direction: String, amount: Int)
    case pause(ms: Int)
    case browser(action: String, target: String?)
    case playYouTube(query: String)
    case window(action: String, target: String?)
    case system(action: String, value: String?)
    case clipboardWrite(String)
    case clipboardRead
    case readDocument
    case findFiles(query: String, directory: String?)
    case finder(ActionFinderCommand)
    case note(title: String, body: String, append: Bool)
    case reminder(title: String, due: Date?, list: String?)
    case event(title: String, start: Date, end: Date)
    case calendar(day: Date)
    case answer(text: String?, info: String?)
    case runCommand(String, cwd: String?)
    case codingAgent(action: String, agent: String?, path: String?, prompt: String?)
}

struct ActionStepError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Decoding

extension ActionStep {
    enum Limits {
        static let textCharacters = 6_000
        static let labelCharacters = 180
        static let urlCharacters = 2_000
        static let commandCharacters = 1_000
        static let keyRepeat = 20
        static let pauseMs = 3_000
        static let expectMs = 5_000
    }

    static let systemActions: Set<String> = [
        "volume_up", "volume_down", "volume_mute", "volume_unmute", "volume_set",
        "brightness_up", "brightness_down",
        "dark_mode_on", "dark_mode_off", "dark_mode_toggle",
        "stay_awake_on", "stay_awake_off", "stay_awake_toggle", "lock_screen",
        "media_play_pause", "media_play", "media_pause", "media_next", "media_previous",
        "open_path", "reveal_path", "notify",
    ]
    static let windowActions: Set<String> = [
        "tile_left", "tile_right", "tile_maximize", "tile_center",
        "minimize", "close", "focus", "list",
    ]
    static let browserActions: Set<String> = [
        "new_tab", "close_tab", "next_tab", "previous_tab", "switch_tab", "list_tabs",
        "reload", "back", "forward", "read_page", "bookmarks", "recent_downloads",
    ]
    static let infoQueries: Set<String> = [
        "battery", "time", "disk", "memory", "volume", "now_playing", "cpu", "network", "profile",
    ]

    static func decode(_ raw: Any) throws -> ActionStep {
        guard let object = raw as? [String: Any], let verb = object["do"] as? String else {
            throw ActionStepError("a step must be an object with \"do\"")
        }
        let fields = StepFields(object: object, verb: verb)
        switch verb {
        case "open_app":
            return .openApp(try fields.text("app", limit: 120))
        case "open_url":
            return .openURL(try fields.url("url"))
        case "press":
            return .press(try fields.target(required: true)!)
        case "type_text":
            return .typeText(
                try fields.text("text", limit: Limits.textCharacters, multiline: true),
                into: try fields.target(required: false), replace: fields.flag("replace"))
        case "key":
            return try fields.key()
        case "set":
            guard let state = ActionUISetState(rawValue: fields.word("state") ?? "") else {
                throw fields.bad("state", "on, off, selected, expanded or collapsed")
            }
            return .set(try fields.target(required: true)!, state)
        case "menu":
            let path = (object["path"] as? [Any])?.compactMap { $0 as? String }
                .map { sanitize($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let path, path.count >= 2, path.count <= ActionMenuPolicy.maxPathComponents else {
                throw fields.bad("path", "a menu and its item, like [\"File\",\"Save\"]")
            }
            return .menu(path)
        case "find":
            guard let query = ActionFindPolicy.cleanedQuery(try fields.text("text", limit: 200)) else {
                throw fields.bad("text", "3 to 60 characters")
            }
            return .find(query)
        case "expect":
            return .expect(try fields.text("text", limit: 120), timeoutMs: Limits.expectMs)
        case "scroll":
            let direction = fields.word("direction") ?? "down"
            guard ["up", "down", "left", "right"].contains(direction) else {
                throw fields.bad("direction", "up, down, left or right")
            }
            return .scroll(direction: direction, amount: fields.count("amount", in: 1...20, default: 5))
        case "pause":
            return .pause(ms: fields.count("ms", in: 0...Limits.pauseMs, default: 300))
        case "browser":
            let action = try fields.choice("action", from: browserActions)
            let opensPage = action == "new_tab" && fields.optional("target") != nil
            return .browser(action: action, target: opensPage
                ? try fields.url("target").absoluteString : fields.optional("target"))
        case "play_youtube":
            return .playYouTube(query: try fields.text("query", limit: 120))
        case "window":
            return .window(action: try fields.choice("action", from: windowActions),
                           target: fields.optional("target"))
        case "system":
            return .system(action: try fields.choice("action", from: systemActions),
                           value: fields.optional("value"))
        case "clipboard":
            guard try fields.choice("action", from: ["read", "write"]) == "write" else {
                return .clipboardRead
            }
            return .clipboardWrite(
                try fields.text("text", limit: Limits.textCharacters, multiline: true))
        case "read_document":
            return .readDocument
        case "find_files":
            return .findFiles(query: try fields.text("query", limit: 120),
                              directory: fields.optional("directory"))
        case "finder":
            return .finder(try fields.finder())
        case "note":
            return .note(title: try fields.text("title", limit: 200),
                         body: try fields.text("body", limit: Limits.textCharacters, multiline: true),
                         append: fields.word("action") == "append")
        case "reminder":
            return .reminder(title: try fields.text("title", limit: 300),
                             due: try fields.date("due", required: false),
                             list: fields.optional("list"))
        case "event":
            let start = try fields.date("start", required: true)!
            let end = try fields.date("end", required: false) ?? start.addingTimeInterval(1_800)
            guard end > start else { throw fields.bad("end", "a time after start") }
            return .event(title: try fields.text("title", limit: 300), start: start, end: end)
        case "calendar":
            return .calendar(day: try fields.date("day", required: false) ?? Date())
        case "answer":
            if let info = fields.word("info") {
                guard infoQueries.contains(info) else {
                    throw fields.bad("info", infoQueries.sorted().joined(separator: ", "))
                }
                return .answer(text: nil, info: info)
            }
            return .answer(text: try fields.text("text", limit: 1_500, multiline: true), info: nil)
        case "run_command":
            return .runCommand(
                try fields.text("command", limit: Limits.commandCharacters, multiline: true),
                cwd: fields.optional("cwd"))
        case "coding_agent":
            return .codingAgent(
                action: try fields.choice("action", from: ["list", "read", "prompt", "start"]),
                agent: fields.optional("agent"), path: fields.optional("path"),
                prompt: fields.optional("prompt"))
        case "malformed":
            throw ActionStepError("a step was not valid JSON: \(fields.optional("text") ?? "")")
        default:
            throw ActionStepError("there is no step called \"\(String(verb.prefix(40)))\"")
        }
    }

    /// Drops control and bidi-override characters. A right-to-left override
    /// in a message would make the confirmation read differently from what
    /// actually gets typed.
    static func sanitize(_ text: String, allowNewlines: Bool = false) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            if scalar == "\t" || (allowNewlines && scalar == "\n") { return true }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned:
                // Joiners hold emoji and Indic text together.
                return scalar == "\u{200D}" || scalar == "\u{200C}"
            default:
                return true
            }
        }))
    }
}

/// Typed reads of one step's JSON fields.
private struct StepFields {
    let object: [String: Any]
    let verb: String

    func bad(_ field: String, _ wanted: String) -> ActionStepError {
        ActionStepError("\(verb) needs \"\(field)\": \(wanted)")
    }

    func text(_ field: String, limit: Int, multiline: Bool = false) throws -> String {
        guard let raw = object[field] as? String else { throw bad(field, "text") }
        let value = ActionStep.sanitize(raw, allowNewlines: multiline)
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw bad(field, "text")
        }
        guard value.count <= limit else { throw bad(field, "at most \(limit) characters") }
        return multiline ? value : value.trimmingCharacters(in: .whitespaces)
    }

    func optional(_ field: String) -> String? {
        let raw = (object[field] as? String) ?? (object[field] as? NSNumber)?.stringValue
        guard let value = raw.map({ ActionStep.sanitize($0, allowNewlines: true) })?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return String(value.prefix(ActionStep.Limits.textCharacters))
    }

    func word(_ field: String) -> String? { optional(field)?.lowercased() }

    func choice(_ field: String, from allowed: Set<String>) throws -> String {
        guard let value = word(field), allowed.contains(value) else {
            throw bad(field, allowed.sorted().joined(separator: ", "))
        }
        return value
    }

    func flag(_ field: String) -> Bool { (object[field] as? NSNumber)?.boolValue ?? false }

    func count(_ field: String, in range: ClosedRange<Int>, default fallback: Int) -> Int {
        guard let value = (object[field] as? NSNumber)?.intValue
            ?? optional(field).flatMap(Int.init) else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    func target(required: Bool) throws -> ActionTarget? {
        var ref = optional("ref")
        if let bare = ref, !bare.hasPrefix("@") { ref = "@" + bare }
        let label = optional("label").map { String($0.prefix(ActionStep.Limits.labelCharacters)) }
        if ref == nil && label == nil {
            if required { throw bad("ref", "a ref from SCREEN, or a \"label\"") }
            return nil
        }
        return ActionTarget(ref: ref, label: label)
    }

    /// `{"key":"k","mods":["cmd"]}`, or the `"cmd+k"` models also write.
    func key() throws -> ActionStep {
        var parts = try text("key", limit: 40).lowercased()
            .split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.popLast().map({ $0.trimmingCharacters(in: .whitespaces) }) else {
            throw bad("key", "a key name")
        }
        parts += (object["mods"] as? [Any])?.compactMap { $0 as? String }
            ?? optional("mods").map { [$0] } ?? []
        var mods: [String] = []
        for part in parts {
            let mod = Self.modifier(part)
            guard ActionModifier.isKnown(mod) else {
                throw bad("mods", "cmd, shift, option or control")
            }
            if !mods.contains(mod) { mods.append(mod) }
        }
        guard ActionKey.isKnown(name) else { throw bad("key", "a key name, not \"\(name)\"") }
        return .key(name: name, mods: mods.sorted(),
                    times: count("times", in: 1...ActionStep.Limits.keyRepeat, default: 1))
    }

    private static func modifier(_ name: String) -> String {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "command", "meta", "⌘": return "cmd"
        case "ctrl", "⌃": return "control"
        case "alt", "opt", "⌥": return "option"
        case "⇧": return "shift"
        case let other: return other
        }
    }

    func url(_ field: String) throws -> URL {
        let raw = try text(field, limit: ActionStep.Limits.urlCharacters)
        let spelled = raw.contains(":") ? raw : "https://" + raw
        guard let url = URL(string: spelled), let scheme = url.scheme, !scheme.isEmpty,
              url.user == nil, url.password == nil else {
            throw bad(field, "a full web address without a username or password")
        }
        return url
    }

    func date(_ field: String, required: Bool) throws -> Date? {
        guard let raw = optional(field) else {
            if required { throw bad(field, "a time like 2026-01-31T09:00") }
            return nil
        }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        if let date = ISO8601DateFormatter().date(from: raw) { return date }
        throw bad(field, "a time like 2026-01-31T09:00")
    }

    func finder() throws -> ActionFinderCommand {
        let action = try choice(
            "action", from: ["selection", "rename", "move", "new_folder", "trash"])
        if action == "selection" { return .selection }
        let path = (try text("path", limit: 1_000) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw bad("path", "a full path") }
        switch action {
        case "rename", "new_folder":
            let name = try text("name", limit: 200)
            guard !name.contains("/"), name != ".", name != ".." else {
                throw bad("name", "a file name, not a path")
            }
            return action == "rename" ? .rename(path: path, name: name)
                : .newFolder(path: path, name: name)
        case "move":
            let folder = (try text("to", limit: 1_000) as NSString).expandingTildeInPath
            guard folder.hasPrefix("/") else { throw bad("to", "a full folder path") }
            return .move(path: path, to: folder)
        default:
            return .trash(path: path)
        }
    }
}

// MARK: - What a step is

extension ActionStep {
    /// True for the steps whose result the planner has to read before it can
    /// write the next line.
    var returnsOutput: Bool {
        switch self {
        case .clipboardRead, .readDocument, .findFiles, .calendar, .runCommand,
             .finder(.selection), .window("list", _):
            return true
        case .browser(let action, _):
            return ["read_page", "list_tabs", "bookmarks", "recent_downloads"].contains(action)
        case .codingAgent(let action, _, _, _):
            return action == "list" || action == "read"
        default:
            return false
        }
    }

    /// The control the step names, if it names one.
    var target: ActionTarget? {
        switch self {
        case .press(let target), .set(let target, _): return target
        case .typeText(_, let target, _): return target
        default: return nil
        }
    }

    var typesText: Bool {
        if case .typeText = self { return true }
        return false
    }

    /// Return, by any of its names: ⌃M, ⌃J and ⌃O do the same.
    var pressesReturn: Bool {
        guard case .key(let name, let mods, _) = self else { return false }
        return name == "return" || name == "enter" || (mods == ["control"] && ["m", "j", "o"].contains(name))
    }

    /// Moves the caret or the highlight and can do nothing else, so pressing it
    /// many times takes one look at the screen.
    var onlyMoves: Bool {
        guard case .key(let name, let mods, _) = self else { return false }
        return ["left", "right", "up", "down", "tab", "page_up", "page_down", "home", "end"].contains(name)
            && (mods.isEmpty || mods == ["shift"])
    }

    /// Puts the clipboard into the focused field.
    var pastes: Bool {
        switch self {
        case .key("v", let mods, _): return mods.contains("cmd")
        case .menu(let path): return path.last?.lowercased().hasPrefix("paste") == true
        default: return false
        }
    }

    /// Synthesizes keystrokes, so it needs the right app in front.
    var needsKeyboard: Bool {
        switch self {
        case .typeText, .key: return true
        default: return false
        }
    }

    /// Acts on whatever app is in front.
    var actsOnFrontApp: Bool {
        switch self {
        case .press, .set, .menu, .scroll, .typeText, .key: return true
        default: return false
        }
    }

    /// Works on the window in front, whichever that is. With an app being
    /// driven behind the user's, that window has to come forward first.
    var usesFrontWindow: Bool {
        switch self {
        case .scroll, .readDocument: return true
        case .window(let action, _): return action != "list"
        default: return false
        }
    }

    /// Short, present tense, for the HUD: "Press “Send”".
    var title: String {
        switch self {
        case .openApp(let app): return "Open \(app)"
        case .openURL(let url): return "Open \(url.host ?? url.scheme ?? "link")"
        case .press(let target): return "Press \(target.shown)"
        case .typeText(let text, _, _): return "Type “\(Self.clip(text, 24))”"
        case .key(let name, let mods, _): return "Press \(ActionKey.symbols(name: name, mods: mods))"
        case .set(let target, let state): return "Set \(target.shown) \(state.rawValue)"
        case .menu(let path): return path.last ?? "Menu"
        case .find(let text): return "Find “\(text)”"
        case .expect(let text, _): return "Wait for “\(text)”"
        case .scroll(let direction, _): return "Scroll \(direction)"
        case .pause: return "Wait"
        case .browser(let action, let target):
            return Self.words(action) + (target.map { " \(Self.clip($0, 24))" } ?? "")
        case .playYouTube(let query): return "Play “\(query)”"
        case .window(let action, _): return Self.words(action)
        case .system(let action, let value):
            return Self.words(action) + (value.map { " \(Self.clip($0, 20))" } ?? "")
        case .clipboardWrite: return "Copy to clipboard"
        case .clipboardRead: return "Read clipboard"
        case .readDocument: return "Read document"
        case .findFiles(let query, _): return "Find files “\(query)”"
        case .finder(let command): return command.title
        case .note(let title, _, let append): return append ? "Add to “\(title)”" : "New note “\(title)”"
        case .reminder(let title, _, _): return "Remind “\(title)”"
        case .event(let title, _, _): return "New event “\(title)”"
        case .calendar: return "Read calendar"
        case .answer: return "Answer"
        case .runCommand(let command, _): return "Run \(Self.clip(command, 28))"
        case .codingAgent(let action, let agent, _, _):
            return "\(Self.words(action)) \(agent ?? "coding agent")"
        }
    }

    /// The step as the planner reads it back: its own words, whole enough to
    /// know they already went in.
    var plannerLine: String {
        switch self {
        case .typeText(let text, let target, _):
            return "type_text \"\(Self.clip(text, 90))\"" + (target.map { " into \($0.shown)" } ?? "")
        case .clipboardWrite(let text): return "clipboard write \"\(Self.clip(text, 60))\""
        case .openURL(let url): return "open_url \(Self.clip(url.absoluteString, 140))"
        case .key(let name, let mods, let times):
            return "key \((mods + [name]).joined(separator: "+"))" + (times > 1 ? " x\(times)" : "")
        default: return title
        }
    }

    /// The step as a log or the task ledger keeps it: never typed text, a
    /// message body, or a full link.
    var receipt: String {
        switch self {
        case .typeText(let text, let target, _):
            return "Type \(text.count) characters" + (target.map { " into \($0.shown)" } ?? "")
        case .clipboardWrite(let text): return "Copy \(text.count) characters"
        case .answer(_, let info): return info.map { "Answer \($0)" } ?? "Answer"
        case .codingAgent(let action, let agent, _, _):
            return "Coding agent \(action) \(agent ?? "")".trimmingCharacters(in: .whitespaces)
        default: return title
        }
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= limit ? flat : flat.prefix(limit) + "…"
    }

    private static func words(_ action: String) -> String {
        let text = action.replacingOccurrences(of: "_", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

extension ActionFinderCommand {
    var title: String {
        func file(_ path: String) -> String { "“\((path as NSString).lastPathComponent)”" }
        switch self {
        case .selection: return "Read Finder selection"
        case .rename(let path, let name): return "Rename \(file(path)) to “\(name)”"
        case .move(let path, let folder): return "Move \(file(path)) to \(file(folder))"
        case .newFolder(_, let name): return "New folder “\(name)”"
        case .trash(let path): return "Trash \(file(path))"
        }
    }
}
