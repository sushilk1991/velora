import Foundation

/// The part of a mode the HUD needs: its name and glyph for the switcher, and
/// the rules that decide when it applies. A snapshot, so the hotkey path never
/// reads a file.
struct ModeChoice: Equatable, Identifiable {
    let name: String
    let symbol: String
    let apps: [String]
    let sites: [String]
    let shortcut: String?
    let contextActiveApp: Bool
    let contextSelection: Bool
    let contextClipboard: Bool
    let autoSend: Bool
    /// The file the mode lives in, when it has one; the rule offer writes to it.
    let stem: String?

    var id: String { name.lowercased() }

    init(_ mode: Mode) {
        name = mode.name
        symbol = mode.symbol
        apps = mode.apps
        sites = mode.sites
        shortcut = mode.shortcut
        contextActiveApp = mode.contextActiveApp
        contextSelection = mode.contextSelection
        contextClipboard = mode.contextClipboard
        autoSend = mode.autoSend
        stem = mode.stem
    }

    init(
        name: String, symbol: String = "slider.horizontal.3", apps: [String] = [],
        sites: [String] = [], shortcut: String? = nil, contextActiveApp: Bool = true,
        contextSelection: Bool = false, contextClipboard: Bool = false,
        autoSend: Bool = false, stem: String? = nil
    ) {
        self.name = name
        self.symbol = symbol
        self.apps = apps
        self.sites = sites
        self.shortcut = shortcut
        self.contextActiveApp = contextActiveApp
        self.contextSelection = contextSelection
        self.contextClipboard = contextClipboard
        self.autoSend = autoSend
        self.stem = stem
    }
}

/// Which mode one dictation gets, for display. Mirrors the engine's
/// `resolve_mode` and the browser refinement in `run_gate`
/// (`engine/src/velora_engine/formatting.py`); the engine stays the authority
/// and the `final` event names the mode that actually ran.
///
///     per-mode shortcut that started the take ─┐
///     HUD pick during this take ───────────────┴▶ explicit   (a pick of the
///     website rule, longest rule wins                          auto mode is no pick)
///     app rule
///     category fallback (Message, Email, Note, Code, Terminal)
///     Default
enum ModeRules {
    enum Source: Equatable {
        case explicit
        case site
        case app
        case category
        case fallback
    }

    struct Resolution: Equatable {
        let mode: ModeChoice
        let source: Source
        /// The website rule that chose the mode, when one did.
        let siteRule: String?
    }

    /// Built-in mode that serves each app category (`_CATEGORY_BUILTIN_MODE`).
    private static let categoryMode: [ModeCategory: String] = [
        .chat: "Message", .email: "Email", .notes: "Note", .code: "Code", .terminal: "Terminal",
    ]

    static func resolve(
        modes: [ModeChoice], bundleID: String?, siteSlug: String? = nil, url: String? = nil,
        explicit: String? = nil
    ) -> Resolution? {
        func named(_ name: String?) -> ModeChoice? {
            guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
            else { return nil }
            return modes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        let defaultMode = named(Mode.defaultName) ?? modes.first
        guard let defaultMode else { return nil }

        if let mode = named(explicit) {
            return Resolution(mode: mode, source: .explicit, siteRule: nil)
        }

        let slug = siteSlug?.lowercased()
        var bestSite: (rule: String, mode: ModeChoice)?
        for mode in modes {
            for rule in mode.sites
            where Mode.siteRule(rule, matchesSlug: slug, url: url)
                && rule.count > (bestSite?.rule.count ?? 0) {
                bestSite = (rule, mode)
            }
        }
        if let bestSite {
            return Resolution(mode: bestSite.mode, source: .site, siteRule: bestSite.rule)
        }

        let key = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let appMode = key.isEmpty
            ? nil : modes.first { $0.apps.contains { $0.lowercased() == key } }
        if let appMode {
            return Resolution(mode: appMode, source: .app, siteRule: nil)
        }

        var category = ModeCategory.category(forBundleID: bundleID)
        // A browser still on Default lets a known web app pick its built-in
        // mode (Gmail → Email, Slack → Message).
        if category == .browser, let slug, let refined = ModeCategory.bySiteSlug[slug] {
            category = refined
        }
        if let category, let mode = named(categoryMode[category]) {
            return Resolution(mode: mode, source: .category, siteRule: nil)
        }
        return Resolution(mode: defaultMode, source: .fallback, siteRule: nil)
    }

    /// The order Tab cycles and the digits count in: Default first, then the
    /// rest A to Z (the order `Mode.loadAll` already gives).
    static func switchOrder(_ modes: [ModeChoice]) -> [ModeChoice] {
        let defaults = modes.filter {
            $0.name.caseInsensitiveCompare(Mode.defaultName) == .orderedSame
        }
        return defaults + modes.filter { choice in !defaults.contains(choice) }
    }

    /// The name a website chip shows: the host of the page, or the known web
    /// app's name for a bare slug.
    static func siteDisplayName(url: String?, slug: String?) -> String? {
        if let url, let host = URL(string: url)?.host?.lowercased(), !host.isEmpty {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        guard let slug, !slug.isEmpty else { return nil }
        return slug.prefix(1).uppercased() + slug.dropFirst()
    }
}

/// The modes as loaded from disk, cached for the hotkey path and refreshed
/// when the Modes pane saves, deletes or resets one.
final class ModeRuleStore {
    static let shared = ModeRuleStore()

    private let directory: URL
    private let lock = NSLock()
    private var cached: [ModeChoice] = []
    private var observer: NSObjectProtocol?

    init(directory: URL = AppConfig.modesDirectory, observing center: NotificationCenter? = .default) {
        self.directory = directory
        reload()
        if let center {
            observer = center.addObserver(
                forName: .veloraModesChanged, object: nil, queue: .main
            ) { [weak self] _ in self?.reload() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func reload() {
        let loaded = Mode.loadAll(from: directory).map(ModeChoice.init)
        lock.lock()
        cached = loaded
        lock.unlock()
    }

    var modes: [ModeChoice] {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    var switchOrder: [ModeChoice] { ModeRules.switchOrder(modes) }

    func choice(named name: String?) -> ModeChoice? {
        guard let name else { return nil }
        return modes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Every mode that has a shortcut, as the hotkey it records.
    var shortcutHotkeys: [(hotkey: Hotkey, mode: String)] {
        modes.compactMap { choice in
            guard let text = choice.shortcut, let hotkey = Hotkey(modeShortcut: text) else {
                return nil
            }
            return (hotkey, choice.name)
        }
    }

    func resolve(
        bundleID: String?, siteSlug: String? = nil, url: String? = nil, explicit: String? = nil
    ) -> ModeRules.Resolution? {
        ModeRules.resolve(
            modes: modes, bundleID: bundleID, siteSlug: siteSlug, url: url, explicit: explicit)
    }
}
