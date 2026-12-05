import AppKit
import Foundation

/// Cached snapshot of the user's macOS development environment and defaults.
///
/// Built once per launch (and persisted with a 1-hour TTL under
/// `~/.velora/cache/system-profile.json`) using live LaunchServices queries
/// (`NSWorkspace.urlForApplication(toOpen:)`) instead of fragile plist parsing.
struct SystemProfile: Codable, Equatable {
    let generatedAt: TimeInterval
    let defaultBrowser: String
    let defaultTerminal: String
    let defaultEditor: String
    let installedCLIs: [String]
    let codingAgents: [String]
    let projectDirs: [String]

    /// Compact single-line summary injected into Action Mode prompts (~60 tokens).
    var promptSummary: String {
        var parts: [String] = []
        if !defaultBrowser.isEmpty { parts.append("browser=\(defaultBrowser)") }
        if !defaultTerminal.isEmpty { parts.append("terminal=\(defaultTerminal)") }
        if !defaultEditor.isEmpty { parts.append("editor=\(defaultEditor)") }
        if !codingAgents.isEmpty {
            parts.append("coding_agents=\(codingAgents.joined(separator: ","))")
        }
        if !installedCLIs.isEmpty {
            parts.append("clis=\(installedCLIs.prefix(10).joined(separator: ","))")
        }
        if !projectDirs.isEmpty {
            parts.append("projects=\(projectDirs.prefix(8).joined(separator: ","))")
        }
        return parts.joined(separator: "; ")
    }

    var humanSummary: String {
        var lines: [String] = []
        if !defaultBrowser.isEmpty { lines.append("Browser: \(defaultBrowser)") }
        if !defaultTerminal.isEmpty { lines.append("Terminal: \(defaultTerminal)") }
        if !defaultEditor.isEmpty { lines.append("Editor: \(defaultEditor)") }
        if !codingAgents.isEmpty {
            lines.append("Agents: \(codingAgents.joined(separator: ", "))")
        }
        if !projectDirs.isEmpty {
            lines.append("Projects: \(projectDirs.prefix(5).joined(separator: ", "))")
        }
        return lines.isEmpty ? "System profile unavailable" : lines.joined(separator: " · ")
    }

    // MARK: - Store & Live Probing

    static let ttlSeconds: TimeInterval = 3600
    private static let lock = NSLock()
    private static var cached: SystemProfile?

    static let cacheURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".velora/cache/system-profile.json")
    }()

    static func current(forceRefresh: Bool = false) -> SystemProfile {
        let now = Date().timeIntervalSince1970
        lock.lock()
        if !forceRefresh, let mem = cached, now - mem.generatedAt < ttlSeconds {
            lock.unlock()
            return mem
        }
        lock.unlock()

        if !forceRefresh, let disk = loadFromDisk(at: cacheURL),
           now - disk.generatedAt < ttlSeconds {
            lock.lock()
            cached = disk
            lock.unlock()
            return disk
        }

        let fresh = probe(now: now)
        lock.lock()
        cached = fresh
        lock.unlock()
        saveToDisk(fresh, to: cacheURL)
        return fresh
    }

    static func probe(now: TimeInterval = Date().timeIntervalSince1970) -> SystemProfile {
        let browser = liveDefaultApp(for: "https://example.com")
        let editor = detectPreferredEditor()
        let terminal = detectPreferredTerminal()
        let searchPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.cargo/bin",
            "\(NSHomeDirectory())/.bun/bin",
        ]
        let cliCandidates = [
            "git", "gh", "brew", "uv", "python3", "node", "npm", "bun",
            "swift", "cargo", "rg", "fd", "jq", "tmux", "docker", "herdr",
        ]
        let agentCandidates = ["claude", "codex", "pi", "opencode", "aider"]

        let installedCLIs = cliCandidates.filter { findExecutable($0, in: searchPaths) != nil }
        let codingAgents = agentCandidates.filter { findExecutable($0, in: searchPaths) != nil }
        let projectDirs = discoverProjectDirs()

        return SystemProfile(
            generatedAt: now,
            defaultBrowser: browser,
            defaultTerminal: terminal,
            defaultEditor: editor,
            installedCLIs: installedCLIs,
            codingAgents: codingAgents,
            projectDirs: projectDirs)
    }

    static func findExecutable(_ name: String, in extraDirs: [String] = []) -> String? {
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        var seen: Set<String> = []
        let dirs = (extraDirs + envPaths + [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
            "\(NSHomeDirectory())/.local/bin",
        ]).filter { seen.insert($0).inserted }
        let fm = FileManager.default
        for dir in dirs {
            let full = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }

    static func loadFromDisk(at url: URL) -> SystemProfile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SystemProfile.self, from: data)
    }

    static func saveToDisk(_ profile: SystemProfile, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(profile) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func liveDefaultApp(for urlString: String) -> String {
        guard let url = URL(string: urlString),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            return ""
        }
        return appURL.deletingPathExtension().lastPathComponent
    }

    private static func detectPreferredTerminal() -> String {
        let preferred = [
            "Ghostty", "Warp", "iTerm", "WezTerm", "Kitty", "Alacritty", "Terminal",
        ]
        let fm = FileManager.default
        for name in preferred {
            for base in ["/Applications", "\(NSHomeDirectory())/Applications", "/System/Applications/Utilities"] {
                if fm.fileExists(atPath: "\(base)/\(name).app") {
                    return name
                }
            }
        }
        return "Terminal"
    }

    private static func detectPreferredEditor() -> String {
        let preferred = [
            "Cursor", "Zed", "Visual Studio Code", "Antigravity", "Sublime Text", "Xcode",
        ]
        let fm = FileManager.default
        for name in preferred {
            for base in ["/Applications", "\(NSHomeDirectory())/Applications"] {
                if fm.fileExists(atPath: "\(base)/\(name).app") {
                    return name
                }
            }
        }
        return ""
    }

    private static func discoverProjectDirs() -> [String] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let roots = ["Code", "Projects", "Developer", "src", "workspace"]
        var found: [(name: String, mtime: Date)] = []
        for root in roots {
            let dir = (home as NSString).appendingPathComponent(root)
            guard let items = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: dir),
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items.prefix(40) {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { continue }
                let mtime = values?.contentModificationDate ?? .distantPast
                found.append(("~/\(root)/\(item.lastPathComponent)", mtime))
            }
        }
        return found.sorted { $0.mtime > $1.mtime }.prefix(10).map(\.name)
    }
}
