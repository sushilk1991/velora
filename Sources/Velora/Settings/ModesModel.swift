import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A dictation mode: the per-context instruction set the engine applies. Mirror
/// of the JSON at `~/.velora/modes/<Name>.json` (see `ModeRecipeDocument`).
struct Mode: Identifiable, Equatable {
    /// A saved mode is its file, so two files that name the same mode
    /// stay two rows; an unsaved one goes by `unsavedID` until saved.
    var id: String { stem ?? unsavedID ?? name }
    var name: String
    var prompt: String
    var formatting: String  // "off" | "light" | "full"
    var apps: [String]
    var vocabulary: [String]
    var replacements: [Replacement]
    /// Website rules: a domain, a URL prefix, or a bare word found in the
    /// host ("claude.ai", "github.com/pulls", "figma"). A site rule beats an
    /// app rule. Stored normalized (`Mode.normalizedSite`).
    var sites: [String] = []
    /// nil keeps standard formatting; an explicit list runs only these rules.
    var steps: [String]?
    /// What the mode is for: picks its default icon and its template.
    var kind: String = "custom"
    /// An SF Symbol name chosen by the user; nil uses the kind's symbol.
    var icon: String?
    var tone: String = "neutral"  // "casual" | "neutral" | "formal"
    /// Switches from `Mode.optionKeys`; a missing key is off.
    var options: [String: Bool] = [:]
    /// Spoken → Output pairs the writing model follows (at most 8).
    var examples: [Example] = []
    var contextActiveApp: Bool = true
    var contextSelection: Bool = false
    var contextClipboard: Bool = false
    /// "Start recording in this mode" hotkey, as `Hotkey.modeShortcutString`.
    var shortcut: String?
    /// Press Return after the text is inserted.
    var autoSend: Bool = false
    /// Built-ins (Default, Raw) are protected from deletion.
    var isProtected: Bool = false
    /// The file this mode lives in ("a" for a.json, "Work" for Work.json),
    /// whatever its name says; nil until it's saved. Delete, Save, rename
    /// and Reset go by it. Compare it lowercased: the disk ignores case.
    var stem: String?
    /// A New Mode or Duplicate row's id ("unsaved:" + UUID) until its
    /// save picks a stem: a name could match a hand-made file's stem
    /// ("New Mode.json" named "Foo").
    var unsavedID: String?

    struct Replacement: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    struct Example: Identifiable, Equatable {
        let id = UUID()
        var input: String
        var output: String

        static func == (lhs: Example, rhs: Example) -> Bool {
            lhs.input == rhs.input && lhs.output == rhs.output
        }
    }

    static let tones = ["casual", "neutral", "formal"]
    static let kinds = ["default", "message", "email", "note", "code", "agent", "raw", "custom"]
    /// `instruction`: the text is a prompt for an AI. `exact_identifiers`:
    /// commands, flags and paths stay as spoken. `literal_symbols`: spoken
    /// symbol names become the symbols.
    static let optionKeys = ["instruction", "exact_identifiers", "literal_symbols"]
    static let maximumExamples = 8
    static let maximumSites = 64

    func option(_ key: String) -> Bool { options[key] ?? false }

    /// The kind a file without a `kind` field has, from its name. Mirrors
    /// `_KIND_BY_NAME` in the engine's config.py.
    static func kind(forName name: String) -> String {
        switch name.lowercased() {
        case "default": return "default"
        case "message": return "message"
        case "email": return "email"
        case "note": return "note"
        case "code", "terminal": return "code"
        case "agent": return "agent"
        case "raw": return "raw"
        default: return "custom"
        }
    }

    /// A website rule as stored and matched: lowercased, no scheme, no
    /// `www.`, no query or fragment, no trailing slash; nil when unusable.
    /// Mirrors `normalize_site_rule` in the engine's config.py.
    static func normalizedSite(_ value: String) -> String? {
        var rule = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = rule.range(of: "://") { rule = String(rule[scheme.upperBound...]) }
        for separator in ["?", "#"] {
            if let cut = rule.range(of: separator) { rule = String(rule[..<cut.lowerBound]) }
        }
        if rule.hasPrefix("www.") { rule.removeFirst(4) }
        while rule.hasSuffix("/") { rule.removeLast() }
        guard !rule.isEmpty, rule.unicodeScalars.count <= 200,
              !rule.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 })
        else { return nil }
        return rule
    }

    /// Whether `rule` covers the detected site slug or page URL. Mirrors
    /// `site_rule_matches` in the engine's config.py.
    static func siteRule(_ rule: String, matchesSlug slug: String?, url: String?) -> Bool {
        if let slug, rule == slug.lowercased() { return true }
        guard var page = url?.lowercased(), !page.isEmpty else { return false }
        if let scheme = page.range(of: "://") { page = String(page[scheme.upperBound...]) }
        for separator in ["?", "#"] {
            if let cut = page.range(of: separator) { page = String(page[..<cut.lowerBound]) }
        }
        let slash = page.firstIndex(of: "/")
        var host = String(slash.map { page[..<$0] } ?? page[...])
        let path = slash.map { String(page[$0...]) } ?? ""
        if let port = host.firstIndex(of: ":") { host = String(host[..<port]) }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let ruleSlash = rule.firstIndex(of: "/")
        let ruleHost = String(ruleSlash.map { rule[..<$0] } ?? rule[...])
        let rulePath = ruleSlash.map { String(rule[$0...]) } ?? ""
        if !ruleHost.contains(".") {
            return rulePath.isEmpty && host.contains(ruleHost)
        }
        guard host == ruleHost || host.hasSuffix("." + ruleHost) else { return false }
        return path.hasPrefix(rulePath)
    }

    /// File stems of the built-ins marked protected (the list's lock).
    private static let protectedStems: Set<String> = ["default", "raw"]

    static let formattingOptions = ["off", "light", "full"]
    /// The steps a hand-written mode file can list. No screen edits them, but
    /// a file that has them keeps them on every save.
    static let processingSteps = ["spoken_commands", "fillers", "punctuation", "replacements"]

    /// The mode a dictation with no stored mode ran in.
    static let defaultName = "Default"

    /// The mode's glyph: the user's pick, else one per kind.
    var symbol: String {
        if let icon, !icon.isEmpty { return icon }
        switch kind {
        case "default": return "star"
        case "message": return "bubble.left"
        case "email": return "envelope"
        case "note": return "note.text"
        case "code": return name.lowercased() == "terminal" ? "terminal" : "chevron.left.forwardslash.chevron.right"
        case "agent": return "sparkles"
        case "raw": return "textformat"
        default: return "slider.horizontal.3"
        }
    }

    /// The kind badge's word.
    var kindLabel: String {
        kind == "custom" ? "Custom" : kind.capitalized
    }

    /// The rail row's quiet second line: "3 apps · 2 sites". Default runs
    /// wherever no other mode claims the app, so it says that when it has none.
    var countSummary: String {
        var parts: [String] = []
        if !apps.isEmpty { parts.append(apps.count == 1 ? "1 app" : "\(apps.count) apps") }
        if !sites.isEmpty { parts.append(sites.count == 1 ? "1 site" : "\(sites.count) sites") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return name.caseInsensitiveCompare(Self.defaultName) == .orderedSame
            ? "Everywhere else" : "No apps or sites"
    }

    /// Every `*.json` in `directory`, plus each mode Velora ships (the
    /// engine's `modes_builtin`) that has no file yet, as the engine
    /// installs them on its next load; default.json and raw.json marked
    /// protected, sorted by name. The Modes pane and History's Reprocess
    /// menu share it.
    static func loadAll(from directory: URL, packaged packagedDirectory: URL? = packagedDirectory) -> [Mode] {
        loadStamped(from: directory, packaged: packagedDirectory).modes
    }

    /// `loadAll`, with the identity of each file it read from `directory`,
    /// by stem: what Save and Reset check before they touch that file. A
    /// packaged mode has none, since no file of the user's was read for it.
    fileprivate static func loadStamped(
        from directory: URL, packaged packagedDirectory: URL?
    ) -> (modes: [Mode], stamps: [String: FileStamp]) {
        let saved = decodeAll(in: directory)
        var loaded = saved.map(\.mode)

        // The engine installs by file stem; rows are keyed by name. Skip a
        // packaged mode that matches either, so no name lists twice.
        let taken = Set(saved.map { $0.stem.lowercased() } + loaded.map { ModesViewModel.slug($0.name) })
        for stock in decodeAll(in: packagedDirectory)
        where !taken.contains(stock.stem.lowercased()) && !taken.contains(ModesViewModel.slug(stock.mode.name)) {
            loaded.append(stock.mode)
        }

        let modes = loaded
            .map { mode in
                // The file, not the name, as Reset and Delete go by it.
                var marked = mode
                if let stem = mode.stem, protectedStems.contains(stem.lowercased()) {
                    marked.isProtected = true
                }
                return marked
            }
            .sorted(by: byName)

        var stamps: [String: FileStamp] = [:]
        for file in saved {
            stamps[file.stem] = file.stamp
        }
        return (modes, stamps)
    }

    /// A to Z by name. Modes that share a name go by file stem, so their
    /// order never depends on how the disk lists them.
    fileprivate static func byName(_ lhs: Mode, _ rhs: Mode) -> Bool {
        switch lhs.name.localizedCaseInsensitiveCompare(rhs.name) {
        case .orderedAscending:
            return true
        case .orderedDescending:
            return false
        case .orderedSame:
            return (lhs.stem ?? "") < (rhs.stem ?? "")
        }
    }

    /// Where the engine's packaged modes live, found in
    /// `ResourceLocator.locateEngine()`'s order but read in place: that
    /// call syncs a bundled engine into Application Support, under the
    /// engine already running from there.
    ///
    ///     VELORA_ENGINE_DIR ─▶ (only that)
    ///     else  Resources/engine ─▶ VeloraEngineDir ─▶ <repo>/engine
    ///     each + src/velora_engine/modes_builtin, first that exists
    static func findPackagedModes(
        environment: [String: String], resources: URL?, bakedEngine: String?, repoRoot: URL?
    ) -> URL? {
        let engines: [URL?]
        if let override = environment["VELORA_ENGINE_DIR"], !override.isEmpty {
            engines = [URL(fileURLWithPath: override, isDirectory: true)]
        } else {
            engines = [
                resources?.appendingPathComponent("engine", isDirectory: true),
                bakedEngine.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) },
                repoRoot?.appendingPathComponent("engine", isDirectory: true),
            ]
        }
        return engines
            .compactMap { $0?.appendingPathComponent(packagedModesPath, isDirectory: true) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static let packagedModesPath = "src/velora_engine/modes_builtin"

    /// This launch's packaged modes, looked up once.
    fileprivate static let packagedDirectory = findPackagedModes(
        environment: ProcessInfo.processInfo.environment,
        resources: Bundle.main.resourceURL,
        bakedEngine: Bundle.main.object(forInfoDictionaryKey: "VeloraEngineDir") as? String,
        repoRoot: ResourceLocator.repoRoot)

    private static let readCache = ModeReadCache()

    /// Every mode file in `folder` with its filename stem, case as on disk,
    /// and its identity, taken before the read so a change after it shows.
    fileprivate static func decodeAll(in folder: URL?) -> [(stem: String, mode: Mode, stamp: FileStamp?)] {
        guard let folder,
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)
        else {
            return []
        }
        let jsonFiles = files.filter { $0.pathExtension == "json" }
        readCache.removeMissing(in: folder, keeping: Set(jsonFiles.map { $0.standardizedFileURL.path }))
        return jsonFiles.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            let stamp = FileStamp(url)
            let stem = url.deletingPathExtension().lastPathComponent
            if var mode = decode(url) {
                mode.stem = stem
                readCache.store(mode, stamp: stamp, at: url)
                return (stem, mode, stamp)
            }
            // Keep both the last valid data and its stamp. Save must still
            // refuse to overwrite the malformed bytes the user is editing.
            guard let previous = readCache.value(at: url) else { return nil }
            return (stem, previous.mode, previous.stamp)
        }
    }

    fileprivate static func decode(_ url: URL) -> Mode? {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["format"] == nil, object["version"] == nil, object["mode"] == nil else { return nil }
        return try? ModeRecipeDocument.decode(data, preservingAssignments: true)
    }

    /// Comma-separated list-field text -> trimmed, non-empty items. The
    /// editor buffers field text locally and parses through this on change.
    static func parseList(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A person-facing name for an assigned app, so no row shows a bundle
    /// ID: the installed app's own name, else a known name, else the ID's
    /// last part as words ("com.example.my-tool" → "My Tool").
    static func applicationName(for bundleID: String, installedName: String?) -> String {
        if let installedName, !installedName.isEmpty {
            return installedName
        }
        if let known = knownApplicationNames[bundleID.lowercased()] {
            return known
        }
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return last
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// Names for the apps Velora's modes ship with and the browsers it
    /// recognises (`ModeCategory.byBundleID`), keyed by lowercased bundle ID.
    /// They title an app's row when it is not installed on this Mac.
    private static let knownApplicationNames: [String: String] = [
        "app.zen-browser.zen": "Zen",
        "com.agiletortoise.drafts-osx": "Drafts",
        "com.apple.dt.xcode": "Xcode",
        "com.apple.iwork.pages": "Pages",
        "com.apple.mail": "Mail",
        "com.apple.mobilesms": "Messages",
        "com.apple.notes": "Notes",
        "com.apple.safari": "Safari",
        "com.apple.terminal": "Terminal",
        "com.apple.textedit": "TextEdit",
        "com.brave.browser": "Brave Browser",
        "com.cmuxterm.app": "cmux",
        "com.culturedcode.thingsmac": "Things",
        "com.exafunction.windsurf": "Windsurf",
        "com.facebook.archon": "Messenger",
        "com.github.wez.wezterm": "WezTerm",
        "com.google.chrome": "Google Chrome",
        "com.googlecode.iterm2": "iTerm",
        "com.hnc.discord": "Discord",
        "com.jetbrains.clion": "CLion",
        "com.jetbrains.datagrip": "DataGrip",
        "com.jetbrains.goland": "GoLand",
        "com.jetbrains.intellij": "IntelliJ IDEA",
        "com.jetbrains.intellij.ce": "IntelliJ IDEA CE",
        "com.jetbrains.phpstorm": "PhpStorm",
        "com.jetbrains.pycharm": "PyCharm",
        "com.jetbrains.pycharm.ce": "PyCharm CE",
        "com.jetbrains.rider": "Rider",
        "com.jetbrains.rubymine": "RubyMine",
        "com.jetbrains.webstorm": "WebStorm",
        "com.kagi.kagimacos": "Orion",
        "com.lukilabs.lukiapp": "Craft",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.microsoft.outlook": "Microsoft Outlook",
        "com.microsoft.teams": "Microsoft Teams classic",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.vscode": "Visual Studio Code",
        "com.microsoft.word": "Microsoft Word",
        "com.mimestream.mimestream": "Mimestream",
        "com.mitchellh.ghostty": "Ghostty",
        "com.operasoftware.opera": "Opera",
        "com.readdle.smartemail-mac": "Spark Classic",
        "com.readdle.sparkdesktop": "Spark",
        "com.sublimetext.3": "Sublime Text 3",
        "com.sublimetext.4": "Sublime Text",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.todesktop.230313mzl4w4u92": "Cursor",
        "com.vivaldi.vivaldi": "Vivaldi",
        "company.thebrowser.browser": "Arc",
        "company.thebrowser.dia": "Dia",
        "dev.warp.warp-stable": "Warp",
        "dev.zed.zed": "Zed",
        "md.obsidian": "Obsidian",
        "net.kovidgoyal.kitty": "kitty",
        "net.shinyfrog.bear": "Bear",
        "net.whatsapp.whatsapp": "WhatsApp",
        "notion.id": "Notion",
        "org.alacritty": "Alacritty",
        "org.mozilla.firefox": "Firefox",
        "org.telegram.desktop": "Telegram Desktop",
        "org.whispersystems.signal-desktop": "Signal",
        "ru.keepcoder.telegram": "Telegram",
    ]

    /// Keeps the first spelling/order of each bundle identifier. Bundle IDs are
    /// compared case-insensitively end to end, including hand-edited JSON.
    static func normalizedApplicationIDs(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
    }

    /// A picker result is authoritative: replace any manually entered casing
    /// of the same identifier without moving its row, then append new apps.
    static func mergingApplicationIDs(existing: [String], selected: [String]) -> [String] {
        let canonical = normalizedApplicationIDs(selected)
        let selectedByKey = Dictionary(
            canonical.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first })
        var emitted: Set<String> = []
        var merged = normalizedApplicationIDs(existing).compactMap { identifier -> String? in
            let key = identifier.lowercased()
            guard let replacement = selectedByKey[key] else { return identifier }
            guard emitted.insert(key).inserted else { return nil }
            return replacement
        }
        for identifier in canonical where emitted.insert(identifier.lowercased()).inserted {
            merged.append(identifier)
        }
        return normalizedApplicationIDs(merged)
    }

    static func firstAssignmentConflict(
        applications: [String], modes: [Mode], excluding selectedID: String?
    ) -> (bundleID: String, modeName: String)? {
        let requested = Set(applications.map { $0.lowercased() })
        guard !requested.isEmpty else { return nil }
        for mode in modes where mode.id != selectedID {
            if let bundleID = mode.apps.first(where: { requested.contains($0.lowercased()) }) {
                return (bundleID, mode.name)
            }
        }
        return nil
    }
}

/// Shared by Modes and History readers. Only existing malformed files retain
/// a snapshot; listing a directory also evicts snapshots of deleted files.
private final class ModeReadCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (mode: Mode, stamp: FileStamp?)] = [:]

    func store(_ mode: Mode, stamp: FileStamp?, at url: URL) {
        lock.lock()
        defer { lock.unlock() }
        entries[url.standardizedFileURL.path] = (mode, stamp)
    }

    func value(at url: URL) -> (mode: Mode, stamp: FileStamp?)? {
        lock.lock()
        defer { lock.unlock() }
        return entries[url.standardizedFileURL.path]
    }

    func removeMissing(in directory: URL, keeping paths: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        let prefix = directory.standardizedFileURL.path + "/"
        entries = entries.filter { !$0.key.hasPrefix(prefix) || paths.contains($0.key) }
    }
}

/// A mode file as it was when read: which file it is (a replace makes a
/// new one) and when its bytes last changed. Save and Reset compare it
/// again before they replace or remove the file.
fileprivate struct FileStamp: Equatable {
    let identifier: NSObject?
    let modified: Date?

    /// nil when there's no file at `url`.
    init?(_ url: URL) {
        // A URL keeps the values it read once; a fresh one reads the disk.
        let fresh = URL(fileURLWithPath: url.path)
        guard let values = try? fresh.resourceValues(
            forKeys: [.fileResourceIdentifierKey, .contentModificationDateKey])
        else {
            return nil
        }
        identifier = values.fileResourceIdentifier as? NSObject
        modified = values.contentModificationDate
    }
}

/// Loads, edits, and persists modes to `~/.velora/modes/`. Edits save
/// themselves: `draft` is written 800 ms after the last change
/// (`scheduleAutosave`), and on every switch away (`flush`), through the one
/// stamp-guarded `save()`. A draft that can't be saved stays in the editor
/// with `saveError` saying why. After any write it posts `.veloraModesChanged`
/// and nudges the running engine with `reload_config`.
final class ModesViewModel: ObservableObject {
    @Published var modes: [Mode] = []
    /// The mode whose editor is open. Always one once any mode exists.
    @Published var selectedID: String?
    /// Editable copy of the selected mode (bound by the editor's cards).
    @Published var draft = Mode(name: "", prompt: "", formatting: "light",
                                apps: [], vocabulary: [], replacements: []) {
        didSet {
            guard draft != oldValue, !settingDraft else { return }
            invalidatePreview()
            draftEdited()
        }
    }
    /// The open mode as it was when its editor opened: what Revert restores.
    @Published private(set) var opened: Mode?
    /// Non-nil when the last save was blocked (e.g. a name collision): the
    /// one inline line under the header.
    @Published var saveError: String?
    /// The last autosave went through and nothing was edited since.
    @Published private(set) var justSaved = false
    /// One line after an app or site moved here from another mode.
    @Published private(set) var moveNote: String?
    /// One line when the shortcut recorder's pick was refused.
    @Published private(set) var shortcutNote: String?
    /// The mode a dictation falls back to when no rule matches.
    @Published private(set) var defaultModeName: String
    @Published var recipeError: String?
    @Published private(set) var reloadWarning: String?
    @Published var previewInput = "" {
        didSet { if previewInput != oldValue { invalidatePreview() } }
    }
    @Published private(set) var previewResult: TextFormattingResult?
    @Published private(set) var previewError: String?
    @Published private(set) var isPreviewing = false

    /// The answer to "Save changes before quitting?".
    enum QuitAnswer {
        case save
        case dontSave
        case cancel
    }

    /// Whether Velora may quit once unsaved mode edits are settled.
    enum QuitCheck: Equatable {
        case quit
        case stay
        /// The save failed; the message says why.
        case failed(String)
    }

    /// Set while the quit prompt, or its failed-save report, is up.
    private static var quitPromptOpen = false
    /// The mode that prompt is about. Its draft is off the books while the
    /// prompt is up: a parked one moved into the prompt's own model.
    private static var quitPromptMode: String?

    /// Mode edits that aren't on disk. An update relaunch waits on them:
    /// its helper hard-exits after quit starts, past any Cancel.
    static func hasUnsavedEdits(open: ModesViewModel?) -> Bool {
        unsavedModeName(open: open) != nil
    }

    /// The mode whose edits aren't on disk, by its saved name: the one the
    /// quit prompt is asking about, else the open pane's dirty draft, else
    /// (no pane open) one parked when the pane closed. nil when all's saved.
    static func unsavedModeName(open: ModesViewModel?) -> String? {
        if quitPromptOpen, let asking = quitPromptMode {
            return asking
        }
        if let open {
            return open.isDirty ? open.unsavedName : nil
        }
        return parked?.name
    }

    /// Velora's answer to Quit; true lets it quit. Unsaved edits go to
    /// `ask`, a failed save to `report`. A quit that arrives while either
    /// is up is cancelled instead of stacking a second prompt.
    static func confirmQuit(
        open: ModesViewModel?, ask: (String) -> QuitAnswer, report: (String) -> Void
    ) -> Bool {
        guard !quitPromptOpen else {
            return false
        }
        quitPromptMode = unsavedModeName(open: open)
        quitPromptOpen = true
        defer {
            quitPromptOpen = false
            quitPromptMode = nil
        }

        switch settleBeforeQuit(open: open, ask: ask) {
        case .quit:
            return true
        case .stay:
            return false
        case .failed(let reason):
            report(reason)
            return false
        }
    }

    private weak var supervisor: EngineSupervisor?
    private let textFormatter: TextFormattingClient
    private var previewRequestID: String?
    private var previewGeneration = 0
    private let directory: URL
    private let packagedDirectory: URL?
    /// Velora's own modes by lowercased filename stem ("code"): what Reset to
    /// Default restores. Empty when the engine project can't be found.
    private let packaged: [String: Mode]
    /// New or duplicated modes that exist only in the list, not on disk.
    private var unsavedIDs: Set<String> = []
    /// Each mode file the list read from `directory`, by stem, as it was
    /// then. Save and Reset replace or remove no file that has changed.
    private var stamps: [String: FileStamp] = [:]
    /// True while the model itself sets `draft` (opening a mode, bookkeeping
    /// after a save), which is not an edit and must not schedule a save.
    private var settingDraft = false
    private var autosave: DispatchWorkItem?
    private var savedFlash: DispatchWorkItem?
    /// How long typing must pause before the draft is written.
    private let autosaveDelay: TimeInterval
    // Test seam: Velora reads and writes `default_mode` in the engine's
    // config.json; Selftest passes its own so it never touches the live one.
    private let readDefaultMode: () -> String
    private let writeDefaultMode: (String) -> Void
    // Test seam: the shortcuts Velora itself uses (name, key); a mode may not
    // take one. Selftest passes a fixed list.
    private let reservedHotkeys: () -> [(name: String, hotkey: Hotkey)]
    // Test seam: Selftest passes a writer that fails partway, as a full
    // disk does, or races another app, and a rename a volume without
    // RENAME_EXCL refuses; Velora passes `diskWriter` and `diskRenameExcl`.
    private let writeBytes: ByteWriter
    private let renameExclusive: ExclusiveRename
    // Test seam: Selftest fails the identity check's read of a file, as a
    // stat error does; Velora always reads it.
    private let canReadStamp: (URL) -> Bool

    /// An unsaved draft left behind when the pane closed. The shell rebuilds
    /// this model on every visit, so the draft waits here, one-shot, for the
    /// next model on the same directory.
    private struct ParkedDraft {
        let directory: URL
        let packagedDirectory: URL?
        let selectedID: String?
        /// The mode's saved name, for the update hold and the quit prompt.
        let name: String
        let draft: Mode
        let unsaved: [Mode]
        /// The draft's file as the list read it; nil when it had none.
        let stamp: FileStamp?
    }

    private static var parked: ParkedDraft?

    /// A mode the next model opens straight into its editor, one-shot
    /// (the window-snapshot harness captures the editor this way).
    private static var pendingOpen: String?

    /// Adds a Spoken → Output pair to the named mode (a built-in is copied
    /// into the modes folder on its first save), through the same
    /// stamp-guarded save as the studio, and posts `.veloraModesChanged`.
    /// For History's "Save as example". It edits the file's examples and
    /// nothing else: it never reads or saves a draft parked when the pane
    /// closed. If that draft is of this mode it gains the example too (and
    /// its file stamp moves with the file), so neither copy drops it; if it
    /// has no room for one, nothing is written and the error says so.
    /// Fails with a readable error when the mode is missing, already has
    /// the example or has eight, or its file can't be written.
    static func appendExample(
        said: String, wanted: String, toMode name: String,
        in directory: URL = AppConfig.modesDirectory
    ) -> Result<Void, Error> {
        let input = said.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !output.isEmpty else {
            return .failure(ExampleError("There is no text to save as an example."))
        }
        let example = Mode.Example(input: input, output: output)
        let model = ModesViewModel(
            supervisor: nil, directory: directory, autosaveDelay: 3600, standalone: true)
        guard let mode = model.modes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return .failure(ExampleError("“\(name)” isn't a mode anymore."))
        }
        model.select(mode.id)
        guard !model.draft.examples.contains(example) else {
            return .failure(ExampleError("“\(mode.name)” already has this example."))
        }
        guard model.draft.examples.count < Mode.maximumExamples else {
            return .failure(ExampleError(
                "“\(mode.name)” already has \(Mode.maximumExamples) examples. Remove one in Modes first."))
        }
        let held = Self.parked.flatMap { $0.directory == directory && $0.selectedID == mode.id ? $0 : nil }
        if let held, !held.draft.examples.contains(example),
           held.draft.examples.count >= Mode.maximumExamples {
            return .failure(ExampleError(
                "Your unsaved changes to “\(mode.name)” already have \(Mode.maximumExamples) examples. Open Modes to finish them first."))
        }

        model.draft.examples.append(example)
        guard model.flush() else {
            return .failure(ExampleError(model.saveError ?? "Couldn't save the example."))
        }
        if let held {
            var draft = held.draft
            if !draft.examples.contains(example) { draft.examples.append(example) }
            Self.parked = ParkedDraft(
                directory: held.directory, packagedDirectory: held.packagedDirectory,
                selectedID: held.selectedID, name: held.name, draft: draft,
                unsaved: held.unsaved, stamp: model.selectedStem.flatMap { model.stamps[$0] })
        }
        return .success(())
    }

    private struct ExampleError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Stems of the modes the engine ships (`modes_builtin`), so a shipped
    /// mode still never deletes or renames, and no other mode takes its
    /// name, when those files can't be found.
    private static let shippedStems: Set<String> = [
        "code", "default", "email", "message", "note", "raw", "terminal",
    ]

    init(
        supervisor: EngineSupervisor?, directory: URL = AppConfig.modesDirectory,
        packagedDirectory: URL? = Mode.packagedDirectory,
        writeBytes: @escaping ByteWriter = ModesViewModel.diskWriter,
        renameExclusive: @escaping ExclusiveRename = ModesViewModel.diskRenameExcl,
        canReadStamp: @escaping (URL) -> Bool = { _ in true },
        autosaveDelay: TimeInterval = 0.8,
        readDefaultMode: @escaping () -> String = { AppConfig.shared.defaultModeName },
        writeDefaultMode: @escaping (String) -> Void = { AppConfig.shared.defaultModeName = $0 },
        reservedHotkeys: @escaping () -> [(name: String, hotkey: Hotkey)] = ModesViewModel.appHotkeys,
        standalone: Bool = false
    ) {
        self.supervisor = supervisor
        self.autosaveDelay = autosaveDelay
        self.readDefaultMode = readDefaultMode
        self.writeDefaultMode = writeDefaultMode
        self.reservedHotkeys = reservedHotkeys
        self.defaultModeName = readDefaultMode()
        self.textFormatter = TextFormattingClient(supervisor: supervisor)
        self.directory = directory
        self.packagedDirectory = packagedDirectory
        self.writeBytes = writeBytes
        self.renameExclusive = renameExclusive
        self.canReadStamp = canReadStamp
        self.packaged = Dictionary(
            Mode.decodeAll(in: packagedDirectory).map { ($0.stem.lowercased(), $0.mode) },
            uniquingKeysWith: { first, _ in first })
        load()
        // A standalone model is a tool, not the pane: it leaves the parked
        // draft and the open request for the pane.
        if !standalone {
            restoreParked()
            openPending()
        }
        if selectedID == nil { select(modes.first?.id) }
    }

    static func requestOpen(_ name: String) {
        pendingOpen = name
    }

    /// Opens the requested mode, by name, once. A parked draft wins; a
    /// request for a mode that no longer exists lapses.
    private func openPending() {
        guard let name = Self.pendingOpen else {
            return
        }
        Self.pendingOpen = nil
        guard selectedID == nil, let mode = modes.first(where: { $0.name == name }) else {
            return
        }
        select(mode.id)
    }

    /// What would be written for `draft`: an example row still empty is the
    /// editor's placeholder, not data, so it is left out of the file.
    private static func savable(_ mode: Mode) -> Mode {
        var copy = mode
        copy.examples.removeAll { $0.input.isBlank && $0.output.isBlank }
        return copy
    }

    /// Why the draft can't be saved, in one line; nil when it can.
    var draftValidationError: String? {
        let toSave = Self.savable(draft)
        do { try ModeRecipeDocument.validate(toSave) }
        catch { return error.localizedDescription }
        if let site = toSave.sites.first(where: { site in
            modes.contains { $0.id != selectedID && $0.sites.contains(site) }
        }), let other = modes.first(where: { $0.id != selectedID && $0.sites.contains(site) }) {
            return "\(site) already belongs to “\(other.name)”."
        }
        if let shortcut = toSave.shortcut, let key = Hotkey(modeShortcut: shortcut),
           let other = modes.first(where: { $0.id != selectedID && $0.shortcut == shortcut }) {
            return "\(key.displayLabel) already starts “\(other.name)”."
        }
        return nil
    }

    var hasSelection: Bool { selectedID != nil }

    /// The open mode's saved name ("Work"), which titles its editor and
    /// alerts while the draft's name is edited.
    var selectedName: String? {
        modes.first { $0.id == selectedID }?.name
    }

    /// What the update hold, its caption and log, and the Save prompts
    /// call the open mode's unsaved edits. A saved mode goes by its saved
    /// name ("Work", not a half-typed "Wor"); a new or duplicated one by
    /// the name it's being given ("Client"), its row's name ("Work Copy")
    /// while that's blank.
    fileprivate var unsavedName: String {
        if selectedStem != nil, let selectedName {
            return selectedName
        }
        return draft.name.trimmingCharacters(in: .whitespaces).isEmpty
            ? selectedName ?? Self.newModeName : draft.name
    }

    private static let newModeName = "New mode"

    /// The open mode ships with Velora, so the editor offers Reset to
    /// Default in place of Delete (the engine reinstalls a deleted one)
    /// and keeps its name.
    var resetsToDefault: Bool {
        guard let stem = selectedStem else {
            return false
        }
        return packaged[stem.lowercased()] != nil || Self.shippedStems.contains(stem.lowercased())
    }

    /// Reset has a packaged file to restore and something to undo.
    var canReset: Bool {
        resetTarget != nil && !isAtDefault
    }

    /// The open mode, draft included, already matches what Reset writes.
    var isAtDefault: Bool {
        guard let target = resetTarget, let selectedID,
              let stored = modes.first(where: { $0.id == selectedID })
        else {
            return false
        }
        return !isDirty && Self.sameContent(stored, target)
    }

    /// One line per packaged app Reset leaves with the mode that took it
    /// since, for the confirm alert: "Cursor stays in Work."
    var resetNotes: [String] {
        (packagedMode?.apps ?? []).compactMap { app in
            keeper(of: app).map { "\(Self.applicationTitle(app)) stays in \($0)." }
        }
    }

    /// What Reset writes: the packaged mode without the apps another mode
    /// has claimed since, so each app keeps one owner.
    private var resetTarget: Mode? {
        guard var stock = packagedMode else {
            return nil
        }
        stock.apps = stock.apps.filter { keeper(of: $0) == nil }
        return stock
    }

    /// The saved mode, other than the open one, that has `bundleID`. An
    /// unsaved new mode claims nothing yet.
    private func keeper(of bundleID: String) -> String? {
        Mode.firstAssignmentConflict(
            applications: [bundleID],
            modes: modes.filter { !unsavedIDs.contains($0.id) },
            excluding: selectedID)?.modeName
    }

    private var packagedMode: Mode? {
        selectedStem.flatMap { packaged[$0.lowercased()] }
    }

    /// The open mode's file stem, once it's on disk (or the engine is
    /// about to install it): the file it was read from, not its name's.
    private var selectedStem: String? {
        guard let selectedID, !unsavedIDs.contains(selectedID) else {
            return nil
        }
        return modes.first { $0.id == selectedID }?.stem
    }

    /// The draft differs from the saved mode, or the mode was never saved.
    /// App lists and vocabulary compare as the editor leaves them on
    /// appear, so opening a hand-edited mode isn't an edit.
    var isDirty: Bool {
        guard let selectedID else {
            return false
        }
        if unsavedIDs.contains(selectedID) {
            return true
        }
        guard let stored = modes.first(where: { $0.id == selectedID }) else {
            return false
        }
        return Self.comparable(draft) != Self.comparable(stored)
    }

    /// A mode Velora ships resets instead of deleting.
    var canDelete: Bool {
        selectedID != nil && !resetsToDefault
    }

    private static func comparable(_ mode: Mode) -> Mode {
        var copy = savable(mode)
        copy.apps = Mode.normalizedApplicationIDs(mode.apps)
        copy.options = mode.options.filter(\.value)
        return copy
    }

    /// Two modes hold the same settings. Replacement pairs compare by text,
    /// since their IDs are minted per load.
    private static func sameContent(_ lhs: Mode, _ rhs: Mode) -> Bool {
        lhs.name == rhs.name
            && lhs.prompt == rhs.prompt
            && lhs.formatting == rhs.formatting
            && lhs.sites == rhs.sites
            && lhs.steps == rhs.steps
            && lhs.kind == rhs.kind
            && lhs.icon == rhs.icon
            && lhs.tone == rhs.tone
            && lhs.options.filter(\.value) == rhs.options.filter(\.value)
            && lhs.examples == rhs.examples
            && lhs.contextActiveApp == rhs.contextActiveApp
            && lhs.contextSelection == rhs.contextSelection
            && lhs.contextClipboard == rhs.contextClipboard
            && (lhs.shortcut ?? "") == (rhs.shortcut ?? "")
            && lhs.autoSend == rhs.autoSend
            && Mode.normalizedApplicationIDs(lhs.apps) == Mode.normalizedApplicationIDs(rhs.apps)
            && lhs.vocabulary == rhs.vocabulary
            && lhs.replacements.map { [$0.key, $0.value] } == rhs.replacements.map { [$0.key, $0.value] }
    }

    /// List order: Default first, since every app without a mode uses it,
    /// then A to Z (modes that share a name by file).
    private static func listOrder(_ lhs: Mode, _ rhs: Mode) -> Bool {
        let lhsIsDefault = lhs.name.caseInsensitiveCompare(Mode.defaultName) == .orderedSame
        let rhsIsDefault = rhs.name.caseInsensitiveCompare(Mode.defaultName) == .orderedSame
        if lhsIsDefault != rhsIsDefault {
            return lhsIsDefault
        }
        return Mode.byName(lhs, rhs)
    }

    // MARK: - Autosave and navigation

    /// An edit to `draft`: restart the 800 ms timer.
    private func draftEdited() {
        justSaved = false
        shortcutNote = nil
        scheduleAutosave()
    }

    /// Writes the draft once typing has paused for `autosaveDelay`.
    func scheduleAutosave() {
        autosave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.autosave = nil
            self?.autosaveTick()
        }
        autosave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autosaveDelay, execute: work)
    }

    /// The timer's save. A name is committed on Return, blur or a flush, not
    /// while it is half typed (each pause would rename the file, announce
    /// the rename, move Dictionary scopes and reload the engine), so the
    /// draft is saved under the mode's saved name and the typed one stays
    /// in the field, pending.
    private func autosaveTick() {
        guard selectedID != nil, isDirty else { return }
        guard let saved = selectedName, draft.name != saved else {
            flush()
            return
        }
        let typed = draft.name
        settingDraft = true
        draft.name = saved
        settingDraft = false
        save()
        settingDraft = true
        draft.name = typed
        settingDraft = false
        justSaved = false
    }

    /// Saves now what the timer would, before the open mode changes, the
    /// pane closes or the window does. True when nothing is left unsaved; on
    /// a draft that can't be saved, false with `saveError` saying why.
    @discardableResult
    func flush() -> Bool {
        autosave?.cancel()
        autosave = nil
        guard selectedID != nil else {
            return true
        }
        guard isDirty else {
            saveError = nil
            return true
        }
        save()
        return saveError == nil
    }

    /// Opens `id`, after saving the draft. A draft that can't be saved holds
    /// the editor (its error line says why; Revert gets out) and returns false.
    @discardableResult
    func requestSelect(_ id: String?) -> Bool {
        guard id != selectedID else {
            return true
        }
        guard flush() else {
            return false
        }
        select(id)
        return true
    }

    /// Imports a recipe file as a new mode.
    func importRecipe(from url: URL) {
        do {
            let imported = try ModeRecipeDocument.read(from: url)
            recipeError = nil
            create(from: imported)
        } catch {
            recipeError = error.localizedDescription
        }
    }

    func importRecipe(data: Data) {
        do {
            let imported = try ModeRecipeDocument.decode(data)
            recipeError = nil
            create(from: imported)
        } catch {
            recipeError = error.localizedDescription
        }
    }

    func previewDraft() {
        let text = previewInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let toTry = Self.savable(draft)
        do { try ModeRecipeDocument.validate(toTry) }
        catch { previewError = error.localizedDescription; return }
        invalidatePreview()
        isPreviewing = true
        let generation = previewGeneration
        previewRequestID = textFormatter.format(text, mode: toTry) { [weak self] result in
            guard let self, self.previewGeneration == generation else { return }
            self.previewRequestID = nil
            self.isPreviewing = false
            switch result {
            case .success(let result): self.previewResult = result
            case .failure(let error): self.previewError = error.localizedDescription
            }
        }
    }

    func invalidatePreview() {
        previewGeneration += 1
        if let previewRequestID { textFormatter.cancel(previewRequestID) }
        previewRequestID = nil
        isPreviewing = false
        previewResult = nil
        previewError = nil
    }

    /// Adds the tested sample and its result to the mode's examples.
    /// False, with `previewError` saying why, when it can't.
    @discardableResult
    func saveResultAsExample() -> Bool {
        let input = previewInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let output = previewResult?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !input.isEmpty, !output.isEmpty else {
            return false
        }
        guard draft.examples.count < Mode.maximumExamples else {
            previewError = "A mode can have at most \(Mode.maximumExamples) examples."
            return false
        }
        draft.examples.append(Mode.Example(input: input, output: output))
        return true
    }

    func exportRecipe(to url: URL) {
        do {
            guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    != directory.resolvingSymlinksInPath().standardizedFileURL else {
                throw ModeRecipeDocument.ValidationError(
                    message: "Choose a location outside Velora's modes folder.")
            }
            let bytes = try ModeRecipeDocument.encode(Self.savable(draft))
            try bytes.write(to: url, options: .atomic)
            recipeError = nil
        } catch {
            recipeError = error.localizedDescription
        }
    }

    /// Asked before any pane switch (`MainWindowSelection.request`). The
    /// draft is saved first and the switch always goes ahead: a draft that
    /// can't be saved is parked for the next visit (`park`), and Quit asks.
    func requestLeave(_ leave: @escaping () -> Void) -> Bool {
        flush()
        return true
    }

    /// Restores the mode as it was when its editor opened, and saves that.
    /// A file another app has changed since is reloaded instead: the opened
    /// copy is stale.
    func revert() {
        autosave?.cancel()
        autosave = nil
        guard selectedID != nil, let opened else {
            return
        }
        if let stem = selectedStem, changedOnDisk(stem: stem) != nil {
            discardDraft()
            return
        }
        setDraft(opened)
        shortcutNote = nil
        saveError = nil
        if isDirty { save() }
    }

    /// Whether Revert has anything to restore.
    var canRevert: Bool {
        guard let opened else { return false }
        return Self.comparable(draft) != Self.comparable(opened) || saveError != nil
    }

    /// Drops the draft. An unsaved new mode goes with it; a saved one is
    /// read from its file again, so a save refused over another app's
    /// change works on that version next.
    private func discardDraft() {
        guard let selectedID else {
            return
        }
        saveError = nil
        if unsavedIDs.contains(selectedID) {
            unsavedIDs.remove(selectedID)
            modes.removeAll { $0.id == selectedID }
            select(modes.first?.id)
            return
        }
        guard let stem = selectedStem else {
            select(selectedID)
            return
        }
        select(reloadRow(stem: stem))
    }

    /// Settles unsaved mode edits before Velora quits: the open pane's
    /// draft, else one parked when the pane closed. `ask` gets the mode's
    /// name and answers Save / Don't Save / Cancel.
    ///
    ///     open draft ──┐                  ┌ Save ─────── .quit, or .failed
    ///                  ├─ dirty? ask(name)┼ Don't Save ─ .quit
    ///     parked ──────┘  clean: .quit    └ Cancel ───── .stay (still parked)
    static func settleBeforeQuit(open: ModesViewModel?, ask: (String) -> QuitAnswer) -> QuitCheck {
        if let open {
            return open.settle(ask)
        }
        guard let parked = Self.parked else {
            return .quit
        }

        // A model on the parked folder takes the draft back as it loads.
        let model = ModesViewModel(
            supervisor: nil, directory: parked.directory,
            packagedDirectory: parked.packagedDirectory)
        let check = model.settle(ask)
        if check != .quit {
            model.park()
        }
        return check
    }

    private func settle(_ ask: (String) -> QuitAnswer) -> QuitCheck {
        // Autosave settles what it can; only a draft that can't be saved asks.
        guard !flush() else {
            return .quit
        }
        switch ask(unsavedName) {
        case .cancel:
            return .stay
        case .dontSave:
            discardDraft()
            return .quit
        case .save:
            save()
            guard let error = saveError else {
                return .quit
            }
            // The quit alert reports it, so the editor's alert doesn't too.
            saveError = nil
            return .failed(error)
        }
    }

    /// Keeps a dirty draft for the next visit (called as the pane closes).
    func park() {
        guard isDirty else {
            Self.parked = nil
            return
        }
        Self.parked = ParkedDraft(
            directory: directory, packagedDirectory: packagedDirectory,
            selectedID: selectedID, name: unsavedName, draft: draft,
            unsaved: modes.filter { unsavedIDs.contains($0.id) },
            stamp: selectedStem.flatMap { stamps[$0] })
    }

    private func restoreParked() {
        guard let parked = Self.parked else {
            return
        }
        Self.parked = nil
        guard parked.directory == directory else {
            return
        }

        for mode in parked.unsaved where !modes.contains(where: { $0.id == mode.id }) {
            modes.append(mode)
            unsavedIDs.insert(mode.id)
        }
        modes.sort(by: Self.listOrder)
        guard let id = parked.selectedID else {
            return
        }
        guard modes.contains(where: { $0.id == id }) else {
            restoreOrphan(parked)
            return
        }
        selectedID = id
        opened = modes.first { $0.id == id }
        setDraft(parked.draft)
        // Save checks the draft against the file it came from: one replaced
        // while the pane was closed is refused, not overwritten.
        if let stem = selectedStem {
            stamps[stem] = parked.stamp
        }
    }

    /// A parked draft whose file went while the pane was closed (deleted,
    /// or no longer a mode Velora can read) comes back as a new, unsaved
    /// mode with its edits, so it still holds Quit and the update. The row
    /// keeps the name Quit asked about ("B"); the draft keeps its fields.
    private func restoreOrphan(_ parked: ParkedDraft) {
        var orphan = parked.draft
        orphan.stem = nil
        orphan.isProtected = false
        orphan.unsavedID = Self.unsavedRowID()
        var row = orphan
        row.name = parked.name
        modes.append(row)
        unsavedIDs.insert(row.id)
        modes.sort(by: Self.listOrder)
        selectedID = row.id
        opened = row
        setDraft(orphan)
    }

    // MARK: - Loading

    /// Reads every `*.json` from the modes directory, then folds in each
    /// packaged mode that has no file yet. A mode that vanished closes its
    /// editor.
    func load() {
        removeStaleTemps()
        let loaded = Mode.loadStamped(from: directory, packaged: packagedDirectory)
        let unreadable = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && Mode.decode($0) == nil }.map(\.lastPathComponent).sorted()
        reloadWarning = unreadable.isEmpty ? nil : "Couldn't load \(unreadable.joined(separator: ", ")). Existing modes keep their last valid settings. Fix the file and reopen Modes."
        modes = loaded.modes.sorted(by: Self.listOrder)
        stamps = loaded.stamps

        if !modes.contains(where: { $0.id == selectedID }) {
            selectedID = nil
        }
    }

    /// Opens `id`: its editor shows a copy of it, which Revert restores.
    func select(_ id: String?) {
        // A saved mode left with nothing unsaved is read from its file
        // again, so a refused save, Delete or Reset works on the version on
        // disk next.
        if selectedID != id, !isDirty, let stem = selectedStem {
            reloadRow(stem: stem)
        }
        selectedID = id
        saveError = nil
        moveNote = nil
        shortcutNote = nil
        justSaved = false
        invalidatePreview()
        if let id, let mode = modes.first(where: { $0.id == id }) {
            opened = mode
            setDraft(mode)
        } else {
            opened = nil
        }
    }

    /// Sets `draft` without it counting as an edit.
    private func setDraft(_ mode: Mode) {
        settingDraft = true
        draft = mode
        settingDraft = false
    }

    // MARK: - Mutations

    /// Adds `template` (a template, an imported recipe) as a new mode and
    /// opens it. It joins the list at once and reaches disk with the next
    /// autosave, so a name typed straight away is the one it is saved under.
    func create(from template: Mode, sample: String = "") {
        guard flush() else { return }
        var mode = template
        mode.name = uniqueName(template.name)
        mode.isProtected = false
        mode.stem = nil
        mode.unsavedID = Self.unsavedRowID()
        mode.apps = []
        mode.sites = []
        mode.shortcut = nil
        modes.append(mode)
        unsavedIDs.insert(mode.id)
        modes.sort(by: Self.listOrder)
        select(mode.id)
        previewInput = sample
        scheduleAutosave()
    }

    /// Copies how the open mode writes into a new mode. The apps, sites and
    /// shortcut stay with the original: each belongs to one mode, so a copy
    /// that kept them could never be saved.
    func duplicate() {
        guard hasSelection, flush() else { return }
        var copy = draft
        copy.name = uniqueName("\(draft.name) Copy")
        copy.isProtected = false
        copy.stem = nil
        copy.unsavedID = Self.unsavedRowID()
        copy.apps = []
        copy.sites = []
        copy.shortcut = nil
        modes.append(copy)
        unsavedIDs.insert(copy.id)
        modes.sort(by: Self.listOrder)
        select(copy.id)
        scheduleAutosave()
    }

    /// Removes the selected mode's file and list entry, then opens the first
    /// mode. Modes Velora ships and Default are refused: the engine would
    /// reinstall them, so they offer Reset to Default instead.
    /// Goes by the selected ID, its file: another file may hold the same
    /// name, and the draft's name may already be edited to another mode's.
    /// The list and the engine change only once the file is gone; a file
    /// another app already deleted is a finished Delete.
    func delete() {
        guard canDelete, let id = selectedID else { return }
        autosave?.cancel()
        autosave = nil
        if let stem = selectedStem {
            if let refusal = removeModeFile(stem: stem) {
                saveError = refusal
                return
            }
            stamps[stem] = nil
        }
        modes.removeAll { $0.id == id }
        unsavedIDs.remove(id)
        reloadEngine()
        select(modes.first?.id)
    }

    /// Removes the file for `stem`, if it's still the one the list read.
    /// Only a file the folder shows missing counts as removed; a folder
    /// Velora can't list refuses. nil once it's gone, else why not.
    private func removeModeFile(stem: String) -> String? {
        let name = selectedName ?? stem
        switch fileInFolder(stem: stem) {
        case .missing:
            return nil
        case .lookupError(let error):
            return "Couldn't delete “\(name)”. \(error.localizedDescription)"
        case .found:
            break
        }

        // Only the file the list read goes, as with Save and Reset.
        if let changed = changedOnDisk(stem: stem) {
            return changed
        }
        do {
            try FileManager.default.removeItem(at: fileURL(stem: stem))
        } catch {
            // Gone anyway (another app removed it meanwhile): done.
            guard case .missing = fileInFolder(stem: stem) else {
                return "Couldn't delete “\(name)”. \(error.localizedDescription)"
            }
        }
        return nil
    }

    /// Writes the mode Velora ships over the open one, dropping the user's
    /// edits but leaving each app another mode took since where it is
    /// (`resetNotes`), and keeps its editor open on the restored mode.
    func resetToDefault() {
        guard let name = selectedName, let stem = selectedStem, let target = resetTarget else {
            return
        }
        autosave?.cancel()
        autosave = nil
        if let changed = changedOnDisk(stem: stem) {
            saveError = changed
            return
        }
        do {
            try writeFile(target, to: fileURL(stem: stem), existing: stamps[stem] != nil ? .replace : .refuse)
        } catch {
            saveError = "Couldn't reset “\(name)”. \(error.localizedDescription)"
            return
        }
        load()
        select(modes.first { $0.stem == stem }?.id)
        reloadEngine()
    }

    /// Writes the draft to its file and reloads the engine; a rename
    /// writes the new file, then removes the old one. Refused before any
    /// write, with `saveError` saying why: a blank name, renaming a mode
    /// Velora ships, a name another mode has (in any case), a file another
    /// mode or a shipped mode uses, an app another mode has, a file already
    /// in the folder that isn't the mode's own, or a failed write.
    func save() {
        guard !draft.name.isBlank else {
            saveError = "Give the mode a name."
            return
        }
        if let error = draftValidationError { saveError = error; return }
        let toSave = Self.savable(draft)

        // A mode Velora ships keeps its name. A rename wrote a second file
        // while the engine reinstalled the shipped one on reload, and both
        // claimed the same apps. Duplicate makes your own version instead.
        if resetsToDefault, let savedName = selectedName, draft.name != savedName {
            saveError = "“\(savedName)” comes with Velora, so it keeps its name. Duplicate it to make your own version."
            return
        }

        // A mode keeps its file through a rename that file still fits: a
        // hand-edited a.json named "B" stays a.json as "B", "b" or "A". A
        // name its file doesn't fit gets a file of its own. Modes collide
        // by file as well as by name: “Email!” is email.json too.
        let stem: String
        if let current = selectedStem,
           selectedName?.caseInsensitiveCompare(draft.name) == .orderedSame
               || current.lowercased() == Self.slug(draft.name) {
            stem = current
        } else {
            stem = Self.slug(draft.name)
        }
        if let other = modes.first(where: {
            $0.id != selectedID
                && (($0.stem?.lowercased() ?? Self.slug($0.name)) == stem.lowercased()
                    || $0.name.caseInsensitiveCompare(draft.name) == .orderedSame)
        }) {
            saveError = "A mode named “\(other.name)” already exists. Choose a different name."
            // A hand-edited file can hold another name: b.json named "C".
            if Self.slug(other.name) != stem.lowercased(), other.name.caseInsensitiveCompare(draft.name) != .orderedSame {
                saveError = "“\(other.name)” is saved as \(stem).json, the file “\(draft.name)” would use. Choose a different name."
            }
            // A mode Velora ships can't change its name, so the other
            // file is what has to go: x.json also named "Email".
            if resetsToDefault, let otherStem = other.stem {
                saveError = "\(otherStem).json is another mode named “\(other.name)”. “\(draft.name)” comes with Velora and keeps its name, so delete \(otherStem).json, then save."
            }
            return
        }

        // A shipped mode's stem stays Velora's even without its file: the
        // engine would install its own file over this one.
        if Self.shippedStems.union(packaged.keys).contains(stem.lowercased()),
           selectedStem?.lowercased() != stem.lowercased() {
            saveError = "“\(draft.name)” is the name of a mode Velora comes with. Choose a different name."
            return
        }

        if let conflict = Mode.firstAssignmentConflict(
            applications: draft.apps, modes: modes, excluding: selectedID
        ) {
            saveError = "\(Self.applicationTitle(conflict.bundleID)) is already assigned to “\(conflict.modeName)”. Each app can activate only one mode."
            return
        }

        // Only the mode's own file is overwritten. The list can miss a
        // file in the folder (one that isn't valid JSON, one added since
        // it loaded, or D.json that a disk ignoring case opens as d.json),
        // so the folder is read again here, and any other target is
        // created fresh: a file that appears after this check fails the
        // write instead of being replaced.
        let ownsTarget = selectedStem?.lowercased() == stem.lowercased()
        if !ownsTarget {
            switch fileInFolder(stem: stem) {
            case .found(let existing):
                saveError = folderHas(existing, stem: stem)
                return
            case .lookupError(let error):
                saveError = "Couldn't save “\(draft.name)”. \(error.localizedDescription)"
                return
            case .missing:
                break
            }
        }

        // The mode's own file, which this save replaces or a rename
        // removes, must still be the one the list read. A change in the
        // microseconds between a check and the write goes unseen; that
        // window is accepted.
        if let current = selectedStem, let changed = changedOnDisk(stem: current) {
            saveError = changed
            return
        }

        AppConfig.shared.ensureVeloraDirectory()
        let target = fileURL(stem: stem)
        do {
            try writeFile(toSave, to: target, existing: ownsTarget && stamps[stem] != nil ? .replace : .refuse)
        } catch CocoaError.fileWriteFileExists {
            // Another app made the file after the check above.
            var existing = "\(stem).json"
            if case .found(let name) = fileInFolder(stem: stem) {
                existing = name
            }
            saveError = folderHas(existing, stem: stem)
            return
        } catch {
            saveError = "Couldn't save “\(draft.name)”. \(error.localizedDescription)"
            return
        }
        let written = FileStamp(target)
        // Set before anything is rewritten: a rename shows against this.
        let previousName = selectedStem != nil ? selectedName : nil

        // A renamed mode's old file goes once the new one is written. If
        // it won't go, the new one goes instead and nothing changes: two
        // files would both claim the mode's apps. The new one is always
        // this save's own creation (`.refuse` above), never a file it
        // found.
        //
        //     create d.json ─▶ remove a.json ─ ok ─▶ commit
        //                          └─ fails ─▶ remove d.json, saveError
        if let oldStem = selectedStem, !ownsTarget {
            let old = fileURL(stem: oldStem)
            let stopped: String?
            if let changed = changedOnDisk(stem: oldStem) {
                // Checked again: it may have changed while the new file was written.
                stopped = changed
            } else {
                do {
                    if FileManager.default.fileExists(atPath: old.path) {
                        try FileManager.default.removeItem(at: old)
                    }
                    stopped = nil
                } catch {
                    stopped = "Couldn't rename “\(selectedName ?? oldStem)”: its file couldn't be removed. \(error.localizedDescription)"
                }
            }
            if let stopped {
                saveError = stopped
                if !removeCreated(target, as: written) {
                    saveError? += " A copy named “\(draft.name)” is left in the modes folder."
                }
                return
            }
            stamps[oldStem] = nil
        }
        saveError = nil
        stamps[stem] = written
        var saved = toSave
        saved.stem = stem
        saved.unsavedID = nil
        settingDraft = true
        draft.stem = stem
        draft.unsavedID = nil
        settingDraft = false
        opened?.stem = stem
        opened?.unsavedID = nil

        if let index = modes.firstIndex(where: { $0.id == selectedID }) {
            modes[index] = saved
        } else {
            modes.append(saved)
        }
        modes.sort(by: Self.listOrder)
        if let selectedID {
            unsavedIDs.remove(selectedID)
        }
        selectedID = saved.id

        // A renamed mode takes its Dictionary scope along, and stays the
        // fallback if it was.
        if let previousName, previousName != draft.name {
            if previousName.caseInsensitiveCompare(defaultModeName) == .orderedSame {
                setDefaultMode(draft.name)
            }
            reloadEngine()
            NotificationCenter.default.post(
                name: .veloraModeRenamed, object: nil,
                userInfo: ["from": previousName, "to": draft.name])
        } else {
            reloadEngine()
        }
        flashSaved()
    }

    /// Shows the "Saved" mark for a moment.
    private func flashSaved() {
        justSaved = true
        savedFlash?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.justSaved = false }
        savedFlash = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // MARK: - Apps, sites, shortcut, default

    /// Adds `bundleID` to the open mode, taking it from the mode that has it
    /// (each app activates one mode) and saying so in `moveNote`. False, with
    /// `saveError` set, when the other mode's file can't be updated.
    @discardableResult
    func assign(app bundleID: String) -> Bool {
        let same: (String) -> Bool = { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        guard let from = takeFromOthers(has: { $0.apps.contains(where: same) },
                                        remove: { $0.apps.removeAll(where: same) }) else {
            return false
        }
        draft.apps = Mode.mergingApplicationIDs(existing: draft.apps, selected: [bundleID])
        let title = Self.applicationTitle(bundleID)
        moveNote = from.first.map { "Moved \(title) here from “\($0)”." }
        return true
    }

    /// Adds a website rule to the open mode, taking it from the mode that
    /// has it. `site` is normalized (`Mode.normalizedSite`); false when it
    /// isn't a usable rule, the mode has it or has 64 already, or the other
    /// mode's file can't be updated.
    @discardableResult
    func assign(site: String) -> Bool {
        guard let rule = Mode.normalizedSite(site), !draft.sites.contains(rule),
              draft.sites.count < Mode.maximumSites else { return false }
        guard let from = takeFromOthers(has: { $0.sites.contains(rule) },
                                        remove: { $0.sites.removeAll { $0 == rule } }) else {
            return false
        }
        draft.sites.append(rule)
        moveNote = from.first.map { "Moved \(rule) here from “\($0)”." }
        return true
    }

    func remove(app bundleID: String) {
        draft.apps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        moveNote = nil
    }

    func remove(site: String) {
        draft.sites.removeAll { $0 == site }
        moveNote = nil
    }

    /// The name of the mode that has `bundleID` or `site` already, if another does.
    func owner(ofApp bundleID: String) -> String? {
        modes.first { $0.id != selectedID && $0.apps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } }?.name
    }

    func owner(ofSite site: String) -> String? {
        guard let rule = Mode.normalizedSite(site) else { return nil }
        return modes.first { $0.id != selectedID && $0.sites.contains(rule) }?.name
    }

    /// Removes an app or site from every other mode that has it, each file
    /// rewritten through the same identity check as Save. nil, with
    /// `saveError` set, when one can't be: then nothing more is changed.
    private func takeFromOthers(
        has: (Mode) -> Bool, remove: (inout Mode) -> Void
    ) -> [String]? {
        var names: [String] = []
        for other in modes where other.id != selectedID && has(other) {
            if let failure = rewrite(row: other.id, edit: remove) {
                saveError = failure
                return nil
            }
            names.append(other.name)
        }
        if !names.isEmpty { reloadEngine() }
        return names
    }

    /// Writes another mode's file with `edit` applied, over the file as the
    /// list read it (never over a changed one). nil when done, else why not.
    private func rewrite(row id: String, edit: (inout Mode) -> Void) -> String? {
        guard let index = modes.firstIndex(where: { $0.id == id }) else { return nil }
        var mode = modes[index]
        edit(&mode)
        if !unsavedIDs.contains(id), let stem = mode.stem {
            if let changed = changedOnDisk(stem: stem) { return changed }
            do {
                try writeFile(mode, to: fileURL(stem: stem), existing: stamps[stem] != nil ? .replace : .refuse)
            } catch {
                return "Couldn't update “\(mode.name)”. \(error.localizedDescription)"
            }
            stamps[stem] = FileStamp(fileURL(stem: stem))
        }
        modes[index] = mode
        return nil
    }

    /// Stores the recorder's pick as the mode's shortcut, or says in
    /// `shortcutNote` why it can't be: it needs a key, and no other mode or
    /// Velora shortcut may already use it. Nil clears it.
    @discardableResult
    func setShortcut(_ hotkey: Hotkey?) -> Bool {
        guard let hotkey else {
            draft.shortcut = nil
            shortcutNote = nil
            return true
        }
        if let refusal = shortcutRefusal(hotkey) {
            shortcutNote = refusal
            return false
        }
        draft.shortcut = hotkey.modeShortcutString
        shortcutNote = nil
        return true
    }

    func shortcutRefusal(_ hotkey: Hotkey) -> String? {
        guard let encoded = hotkey.modeShortcutString else {
            return "A mode shortcut needs a key, not only a modifier."
        }
        if let other = modes.first(where: { $0.id != selectedID && $0.shortcut == encoded }) {
            return "\(hotkey.displayLabel) already starts “\(other.name)”."
        }
        if let reserved = reservedHotkeys().first(where: { $0.hotkey == hotkey }) {
            return "\(hotkey.displayLabel) is already Velora's \(reserved.name) shortcut."
        }
        return nil
    }

    /// Velora's own global shortcuts that are switched on.
    static func appHotkeys() -> [(name: String, hotkey: Hotkey)] {
        let config = AppConfig.shared
        var keys: [(String, Hotkey)] = [("Dictation", config.hotkey)]
        if config.secondDictationEnabled { keys.append(("second dictation", config.secondDictationHotkey)) }
        if config.voiceEdit { keys.append(("Voice Edit", config.editHotkey)) }
        if config.proofreadEnabled { keys.append(("Proofread", config.proofreadHotkey)) }
        if config.streamTypingEnabled { keys.append(("Stream Typing", config.streamTypingHotkey)) }
        if config.actionsEnabled { keys.append(("Action Mode", config.actionHotkey)) }
        if config.dictateAndSendEnabled { keys.append(("Dictate & Send", config.dictateAndSendHotkey)) }
        return keys
    }

    /// Makes the open mode the one dictation falls back to.
    func setAsDefault() {
        guard flush(), let name = selectedName else { return }
        setDefaultMode(name)
        reloadEngine()
    }

    var isDefaultMode: Bool {
        selectedName?.caseInsensitiveCompare(defaultModeName) == .orderedSame
    }

    private func setDefaultMode(_ name: String) {
        writeDefaultMode(name)
        defaultModeName = name
    }

    // MARK: - Persistence

    private func fileURL(stem: String) -> URL {
        directory.appendingPathComponent("\(stem).json")
    }

    /// What the modes folder holds for a stem, read from the disk now.
    private enum FolderLookup {
        /// The file, by its name on disk: "D.json" for "d".
        case found(String)
        /// No such file, or no folder yet.
        case missing
        /// The folder couldn't be listed, so nothing is known.
        case lookupError(Error)
    }

    /// The file in the modes folder that `stem` would write, read from the
    /// disk now and matched ignoring case, as the disk does: "D.json" for
    /// "d". A folder that can't be listed is a `.lookupError`, never empty.
    private func fileInFolder(stem: String) -> FolderLookup {
        let target = "\(stem).json".lowercased()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .lookupError(error)
        }
        guard let name = names.first(where: { $0.lowercased() == target }) else {
            return .missing
        }
        return .found(name)
    }

    /// Why the file for `stem` can't be replaced or removed: it isn't the
    /// file the list read. A mode read from the folder compares its
    /// `FileStamp`. One the folder had no file for (Velora's, not yet
    /// installed) finds any file there now new, unless it's the copy of
    /// Velora's own that the engine installs on reload
    /// (`_ensure_builtin_modes`): that one is stamped as read. nil when
    /// the file is as read.
    ///
    ///     stamped ─── same stamp ──────────▶ nil
    ///             ├── can't stat, then the folder:
    ///             │     missing ───────────▶ unstamped, nil (Save creates it)
    ///             │     found ─────────────▶ "couldn't check", stamp kept
    ///             │     unlistable ────────▶ folderMessage, stamp kept
    ///             ├── unreadable ──────────▶ unreadableMessage
    ///             └── other ───────────────▶ changedMessage
    ///     unstamped ─ no file ─────────────▶ nil
    ///             ├── folder unlistable ───▶ folderMessage
    ///             ├── unreadable ──────────▶ unreadableMessage
    ///             ├── equals packaged[stem] ▶ stamped, nil
    ///             └── anything else ───────▶ changedMessage
    private func changedOnDisk(stem: String) -> String? {
        if let read = stamps[stem] {
            let url = fileURL(stem: stem)
            guard canReadStamp(url), let now = FileStamp(url) else {
                // A stat can fail with the file still there; only the
                // folder showing it missing makes it gone.
                switch fileInFolder(stem: stem) {
                case .missing:
                    // Nothing of anyone's to replace: the stamp goes, so
                    // Save creates the file afresh and exclusively (`.refuse`).
                    stamps[stem] = nil
                    return nil
                case .found(let name):
                    return "Velora couldn't check \(name) for changes. Try again."
                case .lookupError(let error):
                    return Self.folderMessage(error)
                }
            }
            if now == read {
                return nil
            }
            let file = "\(stem).json"
            return Mode.decode(url) == nil ? Self.unreadableMessage(file) : Self.changedMessage(file)
        }

        let file: String
        switch fileInFolder(stem: stem) {
        case .missing:
            return nil
        case .lookupError(let error):
            return Self.folderMessage(error)
        case .found(let name):
            file = name
        }

        // Stamped before the read, as `decodeAll` does, so a change after
        // it still shows.
        let url = directory.appendingPathComponent(file)
        let stamp = FileStamp(url)
        guard let found = Mode.decode(url) else {
            return Self.unreadableMessage(file)
        }
        if let stamp, let shipped = packaged[stem.lowercased()], Self.sameContent(found, shipped) {
            stamps[stem] = stamp
            return nil
        }
        return Self.changedMessage(file)
    }

    /// Every refusal over a file another app changed (Save, Reset,
    /// Delete, a rename's cleanup, a restored draft) says this. Going back
    /// to All Modes rereads the file (`reloadRow`); Don't Save drops an
    /// edit made on the old one.
    private static func changedMessage(_ file: String) -> String {
        "\(file) was changed by another app. Choose Revert to load that version."
    }

    private static func folderMessage(_ error: Error) -> String {
        "Velora couldn't read the modes folder. \(error.localizedDescription)"
    }

    private static func unreadableMessage(_ file: String) -> String {
        "\(file) isn't a mode Velora can read. Fix or remove it, then save."
    }

    /// Save's refusal of a target that's already a file in the folder. A
    /// mode Velora ships can't take another name; its file is most likely
    /// the engine's own install, which the next Save takes as read.
    private func folderHas(_ existing: String, stem: String) -> String {
        let next = resetsToDefault ? "Try saving again." : "Choose a different name."
        return "“\(draft.name)” would be saved as \(stem).json, but the modes folder already has \(existing). \(next)"
    }

    /// Reads the mode at `stem` again as `load()` does, with its stamp, so
    /// its row is the file as it is now: another app's version, Velora's
    /// own once the file is gone, or no row. Returns the row's id, if any.
    ///
    ///     another app replaces a.json ─▶ Save refused
    ///     All Modes ─▶ Don't Save ─▶ reloadRow("a") ─▶ row + stamp = a.json now
    ///                                                  └─▶ next Save writes
    @discardableResult
    private func reloadRow(stem: String) -> String? {
        let loaded = Mode.loadStamped(from: directory, packaged: packagedDirectory)
        let fresh = loaded.modes.first { $0.stem == stem }
            ?? loaded.modes.first { $0.stem?.lowercased() == stem.lowercased() }
        modes.removeAll { $0.stem == stem }
        stamps[stem] = nil
        guard let fresh, let freshStem = fresh.stem else {
            return nil
        }

        modes.removeAll { $0.id == fresh.id }
        modes.append(fresh)
        modes.sort(by: Self.listOrder)
        stamps[freshStem] = loaded.stamps[freshStem]
        return fresh.id
    }

    /// Removes `url`, which this save created, unless it has changed since
    /// (`written`). A rollback never deletes a file it didn't make. True
    /// when the file is gone.
    private func removeCreated(_ url: URL, as written: FileStamp?) -> Bool {
        guard let written, FileStamp(url) == written else {
            return false
        }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// A fresh id for a row that isn't on disk yet.
    private static func unsavedRowID() -> String {
        "unsaved:" + UUID().uuidString
    }

    /// A safe, lowercased filename stem for a mode name. Lowercasing matches the
    /// engine's convention (its built-ins are `default.json` etc.) so editing a
    /// built-in overwrites the same file; sanitizing prevents a name with `/` or
    /// `..` from escaping the modes directory.
    static func slug(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        var result = String(name.lowercased().map { allowed.contains($0) ? $0 : "-" })
        // Collapse any "." runs (blocks "..") and trim leading/trailing separators.
        while result.contains("..") { result = result.replacingOccurrences(of: "..", with: ".") }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return result.isEmpty ? "mode" : result
    }

    /// An app's name for an alert: the installed app's, else a known one.
    private static func applicationTitle(_ bundleID: String) -> String {
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        return Mode.applicationName(
            for: bundleID, installedName: installed?.deletingPathExtension().lastPathComponent)
    }

    /// What `writeFile` does with a file already at its target.
    private enum ExistingFile {
        /// Replace it, atomically: it's the mode's own file.
        case replace
        /// Fail the write: the target must be a new file.
        case refuse
    }

    /// Writes a mode file's bytes to a new file at the URL.
    typealias ByteWriter = (Data, URL) throws -> Void

    /// Velora's writer: creates the file, and fails if one is already there.
    static let diskWriter: ByteWriter = { data, url in
        try data.write(to: url, options: .withoutOverwriting)
    }

    /// Renames a file onto a path that must be free: 0, or the errno.
    typealias ExclusiveRename = (URL, URL) -> Int32

    /// Velora's exclusive rename: EEXIST when the target is taken.
    static let diskRenameExcl: ExclusiveRename = { from, to in
        renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    /// Temp files `writeFile` writes: `.velora-<UUID>.partial`, one length
    /// whatever the mode's name, and never *.json, so neither the engine
    /// nor `decodeAll` reads one.
    private static let tempPrefix = ".velora-"
    private static let tempSuffix = ".partial"
    /// A temp file this old was left by a save that crashed; a younger one
    /// may be another Velora's save still running.
    private static let staleTempAge: TimeInterval = 60 * 60

    /// Removes the temp files a crashed save left in the modes folder:
    /// regular files named exactly `.velora-<UUID>.partial`, an hour old.
    /// A look-alike name, a directory or a symlink is someone else's.
    private func removeStaleTemps() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-Self.staleTempAge).timeIntervalSince1970
        for name in names where Self.isTempName(name) {
            // lstat: the entry itself, never what a symlink points to.
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  TimeInterval(info.st_mtimespec.tv_sec) < cutoff
            else {
                continue
            }
            // unlink never removes a directory, even one swapped in since.
            unlink(path)
        }
    }

    /// `.velora-<UUID>.partial`, with a UUID that parses.
    private static func isTempName(_ name: String) -> Bool {
        guard name.hasPrefix(tempPrefix), name.hasSuffix(tempSuffix) else {
            return false
        }
        let middle = name.dropFirst(tempPrefix.count).dropLast(tempSuffix.count)
        return UUID(uuidString: String(middle)) != nil
    }

    /// Writes `mode` to a temp file beside `url`, then renames it into
    /// place, so `url` is never half written and a failure never touches
    /// it.
    ///
    ///     write .velora-<UUID>.partial ─▶ onto work.json
    ///                  │                    .replace: rename over the file
    ///                  │                    .refuse: `installExclusive`, EEXIST if taken
    ///                  └─── any failure ──▶ remove the temp file only
    private func writeFile(_ mode: Mode, to url: URL, existing: ExistingFile) throws {
        try ModeRecipeDocument.validate(mode)
        let data = try JSONSerialization.data(
            withJSONObject: ModeRecipeDocument.payload(mode), options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent("\(Self.tempPrefix)\(UUID().uuidString)\(Self.tempSuffix)")
        do {
            try writeBytes(data, temp)
            if existing == .replace {
                guard rename(temp.path, url.path) == 0 else {
                    throw Self.renameError(errno, url)
                }
            } else {
                try installExclusive(temp, at: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// Moves `temp` onto `url`, failing with EEXIST if `url` is taken. A
    /// volume without RENAME_EXCL (ENOTSUP, EINVAL) gets a hard link, which
    /// fails the same way, then the temp name goes.
    private func installExclusive(_ temp: URL, at url: URL) throws {
        let code = renameExclusive(temp, url)
        if code == 0 {
            return
        }
        guard code == ENOTSUP || code == EINVAL else {
            throw Self.renameError(code, url)
        }
        guard link(temp.path, url.path) == 0 else {
            throw Self.renameError(errno, url)
        }
        unlink(temp.path)
    }

    /// A failed rename or link onto `url` as Foundation reports a failed write:
    /// EEXIST is `.fileWriteFileExists`, which Save turns into its
    /// "already has" refusal.
    private static func renameError(_ code: Int32, _ url: URL) -> CocoaError {
        let posix = POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        let userInfo: [String: Any] = [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: posix]
        return CocoaError(code == EEXIST ? .fileWriteFileExists : .fileWriteUnknown, userInfo: userInfo)
    }

    private func reloadEngine() {
        ModeApplicationIndex.shared.reload()
        supervisor?.send(["cmd": "reload_config"])
        NotificationCenter.default.post(name: .veloraModesChanged, object: nil)
    }

    /// `base`, numbered past any mode whose file stem it would share.
    private func uniqueName(_ base: String) -> String {
        var name = base
        var n = 2
        let existing = Set(modes.flatMap { [$0.stem?.lowercased(), Self.slug($0.name)].compactMap { $0 } })
            .union(Self.shippedStems)
        while existing.contains(Self.slug(name)) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
