import AppKit
import SwiftUI

// "Use automatically in": the chips that say where a mode switches on, and
// the one popover that adds an app or a website.

/// An installed app a mode can claim.
struct CatalogApp: Identifiable, Equatable {
    let bundleID: String
    let name: String

    var id: String { bundleID.lowercased() }
}

enum ModesAppCatalog {
    /// Every app in the standard folders (`InstalledApps`) with its bundle
    /// ID, A to Z. Velora itself is left out: it cannot activate a mode.
    static func installed() -> [CatalogApp] {
        let own = Bundle.main.bundleIdentifier?.lowercased()
        var seen: Set<String> = []
        return InstalledApps.shared.entries()
            .compactMap { entry -> CatalogApp? in
                guard let identifier = Bundle(url: entry.url)?.bundleIdentifier,
                      identifier.lowercased() != own,
                      seen.insert(identifier.lowercased()).inserted else { return nil }
                return CatalogApp(bundleID: identifier, name: entry.name)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Apps whose name or bundle ID contains `query`, names that start with
    /// it first. An empty query lists them all.
    static func matching(_ apps: [CatalogApp], query: String) -> [CatalogApp] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return apps }
        let hits = apps.filter {
            $0.name.lowercased().contains(needle) || $0.bundleID.lowercased().contains(needle)
        }
        return hits.filter { $0.name.lowercased().hasPrefix(needle) }
            + hits.filter { !$0.name.lowercased().hasPrefix(needle) }
    }

    /// The website rule typed text means, shown before it is added: a domain
    /// or URL ("https://www.GitHub.com/pulls?x" → "github.com/pulls"), or a
    /// bare word that no installed app answers to. nil for anything else.
    static func website(from query: String, appMatches: Int) -> String? {
        guard let rule = Mode.normalizedSite(query) else { return nil }
        let looksLikeAddress = rule.contains(".") || rule.contains("/")
            || query.contains("://")
        return looksLikeAddress || appMatches == 0 ? rule : nil
    }

    /// An app ID pasted into the search: three or more dotted parts, no
    /// slash. Offered when no installed app has it.
    static func bundleID(from query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, !text.contains("/"), !text.contains(" "),
              parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return text
    }

    /// An assigned app's name, installed or not.
    static func name(for bundleID: String) -> String {
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        return Mode.applicationName(
            for: bundleID, installedName: installed?.deletingPathExtension().lastPathComponent)
    }
}

/// The tile an app gets when its icon can't be found: one or two initials on
/// a muted hue taken from the name, the same on every launch.
struct AppMonogram: Equatable {
    let initials: String
    /// 0..<1.
    let hue: Double

    init(name: String) {
        let tokens = name.split { $0 == " " || $0 == "-" || $0 == "." }.map(String.init)
        let first = tokens.first ?? ""
        let capitals = first.filter(\.isUppercase)
        if capitals.count >= 2 {
            // "IntelliJ" → IJ, "PyCharm" → PC
            initials = String(capitals.prefix(2))
        } else if tokens.count >= 2 {
            // "Visual Studio Code" → VS
            initials = tokens.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        } else {
            // "Cursor" → Cu
            initials = String(first.prefix(1)).uppercased() + String(first.dropFirst().prefix(1)).lowercased()
        }
        // FNV-1a over the lowercased name: unlike `hashValue`, it never changes between launches.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.lowercased().utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        hue = Double(hash % 360) / 360
    }
}

/// How a mode's rules are listed: apps with an icon on this Mac first, then
/// the rest, then websites, the first eight unless expanded. Display only:
/// the mode's own order, which decides precedence, is never touched.
enum ModesRuleChips {
    static let collapsedLimit = 8

    enum Item: Hashable {
        case app(String)
        case site(String)
    }

    static func ordered(apps: [String], sites: [String], isInstalled: (String) -> Bool) -> [Item] {
        let installed = apps.filter(isInstalled)
        let others = apps.filter { !isInstalled($0) }
        return (installed + others).map(Item.app) + sites.map(Item.site)
    }

    /// What shows, and how many chips "+ N more" stands for.
    static func visible(_ items: [Item], expanded: Bool) -> (shown: [Item], hidden: Int) {
        guard !expanded, items.count > collapsedLimit else { return (items, 0) }
        return (Array(items.prefix(collapsedLimit)), items.count - collapsedLimit)
    }
}

/// Lays chips out left to right and wraps to the next line.
struct ChipFlow: Layout {
    var spacing: CGFloat = VeloraSpacing.s

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(in: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(in: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, result.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func arrange(in width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), frames)
    }
}

/// One rule as a chip: its icon, its name and a remove button.
struct RuleChip: View {
    enum Kind {
        case app(bundleID: String, installed: Bool)
        case site
    }

    let kind: Kind
    let title: String
    let onRemove: () -> Void

    @State private var hoveringRemove = false

    var body: some View {
        HStack(spacing: 6) {
            switch kind {
            case .app(let bundleID, let installed):
                if installed {
                    AppIconImage(bundleID: bundleID, size: 18)
                } else {
                    MonogramTile(name: title)
                }
            case .site:
                Image(systemName: "globe")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeloraBrand.accent)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(VeloraPanel.accentSoft))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onRemove) {
                // Under the pointer the x lifts onto a small disc, so it
                // reads as its own target inside the chip.
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hoveringRemove ? AnyShapeStyle(.primary) : AnyShapeStyle(VeloraPanel.ink3))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(hoveringRemove ? VeloraPanel.selection : Color.clear))
                    .contentShape(Rectangle())
                    .animation(VeloraMotion.quick, value: hoveringRemove)
            }
            .buttonStyle(.pressable(scale: 0.9))
            .onHover { hoveringRemove = $0 }
            .help(L10n.text("Remove"))
            .accessibilityLabel(L10n.format("Remove %@", title))
        }
        .padding(.leading, 5)
        .padding(.trailing, 5)
        .frame(height: 28)
        .veloraWell()
        .opacity(dimmed ? 0.75 : 1)
        .help(dimmed ? L10n.text("Not installed on this Mac") : title)
    }

    private var dimmed: Bool {
        if case .app(_, let installed) = kind { return !installed }
        return false
    }
}

/// An 18 pt squircle with an app's initials, for an app that isn't installed.
struct MonogramTile: View {
    let name: String

    var body: some View {
        let monogram = AppMonogram(name: name)
        Text(monogram.initials)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(hue: monogram.hue, saturation: 0.5, brightness: 0.56)))
            .accessibilityHidden(true)
    }
}

/// A quiet chip on the selection fill: "+ 9 more", "Show fewer".
struct MoreRulesChip: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 12.5))
            .foregroundStyle(VeloraPanel.ink2)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: VeloraRadius.tile, style: .continuous)
                    .fill(VeloraPanel.selection))
            .contentShape(RoundedRectangle(cornerRadius: VeloraRadius.tile, style: .continuous))
    }
}

/// The dashed "+ Add app or site" chip that opens the picker.
struct AddRuleChip: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
            Text(L10n.text("Add app or site")).font(.system(size: 12.5))
        }
        .foregroundStyle(VeloraBrand.accent)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .overlay(
            RoundedRectangle(cornerRadius: VeloraRadius.tile, style: .continuous)
                .strokeBorder(VeloraBrand.accent.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
        .contentShape(RoundedRectangle(cornerRadius: VeloraRadius.tile, style: .continuous))
    }
}

/// The picker behind "+ Add app or site": one search field, the installed
/// apps under it, and any domain or URL typed into it.
struct AddRuleList: View {
    let apps: [CatalogApp]
    /// The other mode that has this app / website, if any.
    let ownerOfApp: (String) -> String?
    let ownerOfSite: (String) -> String?
    /// Already in this mode.
    let hasApp: (String) -> Bool
    let hasSite: (String) -> Bool
    let onAddApp: (CatalogApp) -> Void
    let onAddSite: (String) -> Void
    var initialQuery = ""

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    static let width: CGFloat = 320
    private static let listHeight: CGFloat = 264

    var body: some View {
        let matches = ModesAppCatalog.matching(apps, query: query)
        let site = ModesAppCatalog.website(from: query, appMatches: matches.count)
        let pasted = ModesAppCatalog.bundleID(from: query)
            .flatMap { id in apps.contains { $0.bundleID.lowercased() == id.lowercased() } ? nil : id }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(L10n.text("Search apps or type a website"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if let site { onAddSite(site) }
                        else if let first = matches.first, !hasApp(first.bundleID) { onAddApp(first) }
                    }
            }
            .padding(.horizontal, VeloraSpacing.m)
            .frame(height: 36)

            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    if let site {
                        row(title: site, sub: subtitle("Website", owner: ownerOfSite(site), has: hasSite(site)),
                            added: hasSite(site)) {
                            Image(systemName: "globe")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                        } action: { onAddSite(site) }
                    }
                    if let pasted {
                        row(title: pasted, sub: subtitle("App by bundle ID", owner: ownerOfApp(pasted), has: hasApp(pasted)),
                            added: hasApp(pasted)) {
                            AppIconImage(bundleID: pasted, size: 24)
                        } action: { onAddApp(CatalogApp(bundleID: pasted, name: ModesAppCatalog.name(for: pasted))) }
                    }
                    ForEach(matches) { app in
                        row(title: app.name,
                            sub: subtitle(nil, owner: ownerOfApp(app.bundleID), has: hasApp(app.bundleID)),
                            added: hasApp(app.bundleID)) {
                            AppIconImage(bundleID: app.bundleID, size: 24)
                        } action: { onAddApp(app) }
                    }
                    if matches.isEmpty, site == nil, pasted == nil {
                        Text(L10n.text("No matching apps. Type a domain like claude.ai to add a website."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(VeloraSpacing.m)
                    }
                }
                .padding(.vertical, VeloraSpacing.xs)
            }
            .frame(height: Self.listHeight)
        }
        .frame(width: Self.width)
        .tint(VeloraBrand.accent)
        .onAppear {
            query = initialQuery
            searchFocused = true
        }
    }

    /// "Website", or "Website · Moves from “Email”"; nil with nothing to say.
    private func subtitle(_ kind: String?, owner: String?, has: Bool) -> String? {
        if has { return kind.map { L10n.text($0) } }
        let move = owner.map { L10n.format("Moves from “%@”", $0) }
        return [kind.map { L10n.text($0) }, move].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
    }

    private func row<Icon: View>(
        title: String, sub: String?, added: Bool,
        @ViewBuilder icon: () -> Icon, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: VeloraSpacing.m) {
                icon()
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                    if let sub {
                        Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if added {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(L10n.text("Added"))
                }
            }
            .padding(.horizontal, VeloraSpacing.m)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(added)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
