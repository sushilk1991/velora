import Foundation

/// Gives the controls on screen short names that stay put, and writes the
/// screen the way a planner reads it.
///
///     @e4 textarea "Message #general" focused
///     @e7 button "New message"
///       text "Drafts & sent"
///
/// A ref belongs to a control's identity (role, name, where it hangs), not to
/// its place in one snapshot. So `@e7` is still "New message" after a banner
/// pushes everything down, the next screen can be sent as the lines that
/// changed, and a stale ref is found again by looking once more.
struct ActionUIRefs {
    private struct Identity: Hashable {
        let role: String
        let label: String
        /// The nearest named container, which tells two "Delete" buttons apart.
        let place: String
        let ordinal: Int
    }

    /// Longest list of names one plan turn gets; the engine cuts further for
    /// small models.
    static let maxLines = 700

    private var refs: [Identity: String] = [:]
    private var next = 1
    private var current: [String: ActionUIElement] = [:]
    /// How many controls shared a name when the planner last read the screen.
    private var twins: [String: Int] = [:]
    private var seenTwins: [String: Int] = [:]
    private var names: [Int: String] = [:]
    private var lastRead: (app: String, lines: [String])?

    private(set) var snapshot: ActionUISnapshot?

    /// Take in a fresh look at the screen. Refs that still exist keep their
    /// names; new controls get new ones.
    mutating func update(_ fresh: ActionUISnapshot?) {
        snapshot = fresh
        current = [:]
        twins = [:]
        names = [:]
        guard let fresh else { return }

        let children = Dictionary(grouping: fresh.elements.filter { $0.parentIndex != nil },
                                  by: { $0.parentIndex! })
        let byIndex = Dictionary(fresh.elements.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for element in fresh.elements {
            names[element.index] = element.label.flatMap { $0.isEmpty ? nil : $0 }
                ?? (element.isControl ? Self.borrowedName(element, children) : nil)
        }
        var count: [Identity: Int] = [:]
        for element in fresh.elements where element.isControl {
            var parent = element.parentIndex.flatMap { byIndex[$0] }
            while let candidate = parent, names[candidate.index] == nil {
                parent = candidate.parentIndex.flatMap { byIndex[$0] }
            }
            let group = Identity(
                role: element.role, label: AppMatcher.normalize(names[element.index] ?? ""),
                place: AppMatcher.normalize(parent.flatMap { names[$0.index] } ?? ""), ordinal: 0)
            let ordinal = count[group, default: 0]
            count[group] = ordinal + 1
            let identity = Identity(role: group.role, label: group.label,
                                    place: group.place, ordinal: ordinal)
            let ref = refs[identity] ?? {
                let made = "@e\(next)"
                next += 1
                refs[identity] = made
                return made
            }()
            current[ref] = element
        }
        for (ref, element) in current {
            twins[ref] = current.values.filter {
                $0.role == element.role && names[$0.index] == names[element.index]
            }.count
        }
    }

    // MARK: Finding a control

    /// The control behind a ref in the latest look. Nil when it is gone, or
    /// when look-alikes appeared or vanished since the planner read the
    /// screen: "the second Delete" may no longer be the one it meant.
    func element(_ ref: String) -> ActionUIElement? {
        guard let element = current[ref] else { return nil }
        if let before = seenTwins[ref], before > 1, before != twins[ref] { return nil }
        return element
    }

    /// The control a person would mean by a name: the whole name first, then
    /// a control whose name contains it.
    func element(labelled label: String, editable: Bool = false) -> ActionUIElement? {
        guard let snapshot else { return nil }
        let wanted = AppMatcher.normalize(label)
        guard !wanted.isEmpty else { return nil }
        let candidates = snapshot.elements.filter {
            $0.enabled && $0.isControl && (!editable || ActionSafetyGate.isEditable($0.role))
        }
        if let exact = candidates.first(where: { AppMatcher.normalize(name(of: $0)) == wanted }) {
            return exact
        }
        return candidates
            .filter { AppMatcher.contextMatches([label], in: [name(of: $0)]) }
            .min { name(of: $0).count < name(of: $1).count }
    }

    func name(of element: ActionUIElement) -> String { names[element.index] ?? "" }

    /// Whether some text is on screen, as a whole word run.
    func shows(_ text: String) -> Bool {
        guard let snapshot else { return false }
        return AppMatcher.contextMatches([text], in: [snapshot.windowTitle])
            || snapshot.elements.contains { AppMatcher.contextMatches([text], in: [$0.label]) }
    }

    /// Changes when anything readable on screen does.
    var fingerprint: Int { render().hashValue }

    /// All text on screen, for telling what the planner has seen.
    var text: String {
        ([snapshot?.windowTitle] + (snapshot?.elements.map(\.label) ?? []))
            .compactMap { $0 }.joined(separator: "\n")
    }

    /// Words of an open sheet or dialog.
    var dialogText: String {
        guard let snapshot, let dialog = snapshot.elements.last(where: {
            ["AXSheet", "AXDialog"].contains($0.role)
        }) else { return "" }
        var inside: Set<Int> = [dialog.index]
        var words = [dialog.label ?? ""]
        for element in snapshot.elements where element.parentIndex.map(inside.contains) == true {
            inside.insert(element.index)
            // Its buttons are judged by their own names.
            if !element.actions.contains(ActionUICapability.axPress) { words.append(element.label ?? "") }
        }
        return words.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: Reading the screen out

    /// The screen for the planner: all of it, and what changed since it last
    /// read the same app when that is the shorter story.
    mutating func read() -> (tree: String, diff: String?) {
        let lines = render()
        defer {
            lastRead = snapshot.map { ($0.bundleID, lines) }
            seenTwins = twins
        }
        var tree = lines.joined(separator: "\n")
        if snapshot?.complete == false {
            tree += "\n(this window is too large to list; use find for anything missing)"
        }
        if !menuLines.isEmpty { tree += "\n" + menuLines.joined(separator: "\n") }
        guard let lastRead, lastRead.app == snapshot?.bundleID else { return (tree, nil) }
        let old = Dictionary(lastRead.lines.map { (Self.key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let new = Dictionary(lines.map { (Self.key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let gone = lastRead.lines.filter { new[Self.key($0)] == nil }
        let added = lines.filter { line in
            old[Self.key(line)]?.trimmingCharacters(in: .whitespaces)
                != line.trimmingCharacters(in: .whitespaces)
        }
        let changes = gone.map { "- " + $0.trimmingCharacters(in: .whitespaces) }
            + added.map { "+ " + $0.trimmingCharacters(in: .whitespaces) }
        guard changes.count <= max(12, lines.count / 2) else { return (tree, nil) }
        return (tree, changes.joined(separator: "\n"))
    }

    /// A line's identity: its ref, or for plain text the text.
    private static func key(_ line: String) -> String {
        let body = line.trimmingCharacters(in: .whitespaces)
        return body.hasPrefix("@") ? String(body.prefix { $0 != " " }) : body
    }

    /// The tree in reading order. Snapshots list it level by level.
    private func render() -> [String] {
        guard let snapshot else { return [] }
        let refByIndex = Dictionary(current.map { ($0.value.index, $0.key) }, uniquingKeysWith: { a, _ in a })
        let known = Set(snapshot.elements.map(\.index))
        var children: [Int: [ActionUIElement]] = [:]
        var pending: [(element: ActionUIElement, level: Int, said: String)] = []
        for element in snapshot.elements.reversed() {
            if let parent = element.parentIndex, known.contains(parent), parent != element.index {
                children[parent, default: []].append(element)
            } else {
                pending.append((element, 0, ""))
            }
        }
        var lines: [String] = []
        while let (element, level, said) = pending.popLast(), lines.count < Self.maxLines {
            let name = names[element.index] ?? ""
            let ref = refByIndex[element.index]
            // A wrapper with nothing to say, or text its parent already said.
            let silent = ref == nil && (name.isEmpty || said.contains(name))
            if !silent { lines.append(line(element, ref: ref, name: name, level: level)) }
            for child in children[element.index] ?? [] {
                pending.append((child, silent ? level : min(level + 1, 6), silent ? said : name))
            }
        }
        return lines
    }

    private func line(_ element: ActionUIElement, ref: String?, name: String, level: Int) -> String {
        var parts = [ref, Self.role(element.role)].compactMap { $0 }
        if !name.isEmpty { parts.append("\"\(ActionStep.clip(name, ref == nil ? 400 : 120))\"") }
        if element.focused { parts.append("focused") }
        if element.selected { parts.append("selected") }
        if let toggle = element.toggle { parts.append(toggle.rawValue) }
        if let expanded = element.expanded { parts.append(expanded ? "expanded" : "collapsed") }
        if !element.enabled { parts.append("disabled") }
        return String(repeating: " ", count: level) + parts.joined(separator: " ")
    }

    /// "File: New Window, Close Tab, Share > Email Link". Last, so a small
    /// model's shorter view drops it before it drops the window.
    private var menuLines: [String] {
        guard let bar = snapshot?.menuBar, !bar.items.isEmpty else { return [] }
        var lines = ["MENU BAR"]
        var room = 3_000
        for top in bar.top {
            let items = bar.items.filter { $0.first == top }
                .map { $0.dropFirst().joined(separator: " > ") }.joined(separator: ", ")
            guard !items.isEmpty, room > 0 else { continue }
            lines.append("\(top): \(items)".prefix(room).description)
            room -= items.count
        }
        return lines
    }

    static func role(_ role: String) -> String {
        switch role {
        case "AXTextField": return "field"
        case "AXSecureTextField": return "password field"
        case "AXTextArea": return "textarea"
        case "AXSearchField": return "search"
        case "AXStaticText": return "text"
        case "AXCheckBox", "AXSwitch": return "switch"
        case "AXPopUpButton", "AXMenuButton": return "popup"
        case let other: return String(other.dropFirst(other.hasPrefix("AX") ? 2 : 0)).lowercased()
        }
    }

    /// A pressable container without a name of its own takes its text's, as a
    /// person would call an Electron row by what is written in it.
    private static func borrowedName(
        _ element: ActionUIElement, _ children: [Int: [ActionUIElement]]
    ) -> String? {
        var queue = children[element.index] ?? []
        var words: [String] = []
        var looked = 0
        while !queue.isEmpty, looked < 12, words.count < 2 {
            let child = queue.removeFirst()
            looked += 1
            if let label = child.label, !label.isEmpty { words.append(label) }
            else { queue += children[child.index] ?? [] }
        }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

extension ActionUIElement {
    /// Something a step can act on, as opposed to text and wrappers.
    var isControl: Bool {
        !actions.isEmpty || !settable.isEmpty || ActionSafetyGate.isEditable(role)
    }
}
