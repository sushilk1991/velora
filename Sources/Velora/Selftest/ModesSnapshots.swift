#if DEBUG && !VELORA_DISTRIBUTION
import AppKit
import SwiftUI

/// Headless renders of the Modes studio: an email mode with apps, sites, a
/// shortcut and examples; an agent mode with its switches; a mode with
/// Cleanup off (Instructions locked); the template chooser and the add-app-
/// or-site list (popovers are their own windows, so their content is drawn
/// alone). Fixture modes live in a scratch folder, never ~/.velora/modes.
enum ModesSnapshots {
    private static let width: CGFloat = 1060

    /// `VELORA_SNAPSHOT_ONLY=modes`.
    @MainActor
    static func renderOnly(into dir: URL) {
        let modes = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-modes-snapshot-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: modes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: modes) }
        seed(modes)

        // The first overlay scroller shown in a process flashes its track; a
        // throwaway render absorbs that so the real ones show the resting state.
        ModesViewModel.requestOpen("Email")
        capture(ModesSettingsView(supervisor: nil, selection: MainWindowSelection(), directory: modes),
                size: NSSize(width: width, height: 900), name: "warmup", dir: modes, settle: 1.0)

        // The last is narrow: Style and Shortcut stack below 620 pt of editor.
        for (name, mode, height, wide) in [
            ("modes-email", "Email", CGFloat(1500), width),
            ("modes-agent", "Prompt", CGFloat(1300), width),
            ("modes-cleanup-off", "Weekly planning notes and quick scratch captures", CGFloat(1300), width),
            ("modes-narrow", "Email", CGFloat(1800), CGFloat(760)),
        ] {
            ModesViewModel.requestOpen(mode)
            let view = ModesSettingsView(supervisor: nil, selection: MainWindowSelection(), directory: modes)
            capture(view, size: NSSize(width: wide, height: height), name: name, dir: dir, settle: 1.0)
        }

        capture(
            ModeTemplateList(onPick: { _ in }, onImport: {}).padding(VeloraSpacing.m),
            size: NSSize(width: 340, height: 420), name: "modes-templates", dir: dir)

        let catalog = [
            ("com.apple.mail", "Mail"), ("com.apple.Safari", "Safari"), ("com.apple.Notes", "Notes"),
            ("com.apple.Terminal", "Terminal"), ("com.apple.TextEdit", "TextEdit"),
            ("com.apple.MobileSMS", "Messages"), ("com.apple.iCal", "Calendar"),
        ].map { CatalogApp(bundleID: $0.0, name: $0.1) }
        for (name, query) in [("modes-add-app", ""), ("modes-add-site", "https://www.Linear.app/team/issues?x=1")] {
            capture(
                AddRuleList(
                    apps: catalog,
                    ownerOfApp: { $0 == "com.apple.mail" ? "Email" : nil },
                    ownerOfSite: { $0 == "mail.google.com" ? "Email" : nil },
                    hasApp: { $0 == "com.apple.Notes" }, hasSite: { _ in false },
                    onAddApp: { _ in }, onAddSite: { _ in }, initialQuery: query),
                size: NSSize(width: AddRuleList.width + 24, height: 360), name: name, dir: dir)
        }
    }

    private static func seed(_ folder: URL) {
        func write(_ stem: String, _ json: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                try? data.write(to: folder.appendingPathComponent("\(stem).json"))
            }
        }
        write("default", ["name": "Default", "prompt": "Fix punctuation and remove fillers.", "formatting": "light"])
        write("email", [
            "name": "Email", "kind": "email", "formatting": "full", "tone": "formal",
            "prompt": "Write a clear, polite email. Keep every fact, name and date I give. Start with a greeting when I address someone, and end with a short sign-off.",
            "apps": ["com.apple.mail"], "sites": ["mail.google.com", "outlook.office.com"],
            "shortcut": "ctrl+key18",
            "examples": [
                ["input": "hey sam can you send the deck by friday thanks",
                 "output": "Hi Sam,\n\nCould you send the deck by Friday?\n\nThanks"],
                ["input": "quick update the launch is on track",
                 "output": "Quick update: the launch is on track."],
            ],
            "vocabulary": ["Velora", "Kubernetes", "Anviti", "OKR"],
            "replacements": ["cloud code": "Claude Code", "k eight s": "K8s"],
        ])
        write("message", [
            "name": "Messages", "kind": "message", "formatting": "light", "tone": "casual",
            "prompt": "Keep it short and natural.", "apps": ["com.apple.MobileSMS", "com.tinyspeck.slackmacgap"],
            "sites": ["web.whatsapp.com"], "shortcut": "ctrl+key19",
        ])
        write("prompt", [
            "name": "Prompt", "kind": "agent", "formatting": "full", "tone": "neutral",
            "prompt": "The text is a prompt for an AI coding agent. Keep file names, flags and commands exact.",
            "options": ["instruction": true, "exact_identifiers": true],
            "apps": ["com.apple.Terminal"], "sites": ["claude.ai", "chatgpt.com"],
            "context_selection": true,
        ])
        write("raw-notes", [
            "name": "Weekly planning notes and quick scratch captures", "kind": "raw", "formatting": "off", "tone": "neutral",
            "prompt": "Kept for when cleanup is switched back on.", "apps": ["com.apple.Notes"],
        ])
    }

    /// Hosts `view` offscreen in a window of `size` and writes it as a PNG.
    @MainActor
    private static func capture<V: View>(
        _ view: V, size: NSSize, name: String, dir: URL, settle: TimeInterval = 0.5
    ) {
        let hosting = NSHostingView(rootView: view.padding(24).background(VeloraPanel.canvas))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = VeloraPanel.canvasColor
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: settle))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let url = dir.appendingPathComponent("\(name).png")
        try? data.write(to: url)
        NSLog("Velora: snapshot wrote %@", url.path)
    }
}
#endif
