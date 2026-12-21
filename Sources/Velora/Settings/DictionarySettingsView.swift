import AppKit
import SwiftUI

struct DictionaryDraft: Equatable {
    var writeAs: String
    var heardAs: String?

    func validated() throws -> DictionaryDraft {
        let written = try DictionaryValue(writeAs)
        let trimmedHeard = heardAs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let heard = trimmedHeard.isEmpty ? nil : try DictionaryValue(trimmedHeard).text
        return DictionaryDraft(writeAs: written.text, heardAs: heard)
    }

    var riskWarning: String? {
        let output = writeAs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let heard = try? heardAs.map(DictionaryValue.init),
              !output.isEmpty,
              heard.text.split(separator: " ").count == 1,
              LearningStore.isRealWord(heard.text.lowercased()) else { return nil }
        return "“\(heard.text)” is a common word. Velora will replace every exact occurrence with “\(output)”."
    }
}

enum DictionarySettingsLogic {
    /// Which entries the pane lists: those that apply everywhere, those
    /// limited to one mode (by its lowercased name), or all of them.
    enum ScopeFilter: Hashable {
        case everywhere
        case mode(String)
        case all

        var modeKey: String? {
            if case .mode(let key) = self { return key }
            return nil
        }
    }

    static func filtered(_ rows: [DictionaryRow], query: String) -> [DictionaryRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return rows }
        return rows.filter { row in
            row.writeAs.localizedCaseInsensitiveContains(needle)
                || (row.heardAs?.localizedCaseInsensitiveContains(needle) ?? false)
                || (row.mode?.localizedCaseInsensitiveContains(needle) ?? false)
                || row.source.rawValue.localizedCaseInsensitiveContains(needle)
                || sourceLabel(row).localizedCaseInsensitiveContains(needle)
        }
    }

    static func scoped(_ rows: [DictionaryRow], to filter: ScopeFilter) -> [DictionaryRow] {
        switch filter {
        case .all: return rows
        case .everywhere: return rows.filter { $0.mode == nil }
        case .mode(let key): return rows.filter { $0.mode.map(DictionaryScope.key) == key }
        }
    }

    /// A row's caption: the phrase it replaces, then where it came from when
    /// Velora learned it. Words you added say nothing about their origin.
    ///
    ///     When Velora hears “social kumar” · From your edit     (learned)
    ///     When Velora hears “cube control”                      (added)
    ///     Found in your dictations                              (auto word)
    static func caption(_ row: DictionaryRow) -> String? {
        let origin = row.source == .added ? nil : sourceLabel(row)
        let heard = row.heardAs.map { "When Velora hears “\($0)”" }
        let parts = [heard, origin].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The test's "after" line with what the Dictionary changed highlighted.
    static func highlighted(_ report: DictionaryTester.Report) -> AttributedString {
        var text = AttributedString()
        for segment in TextDiff.words(from: report.before, to: report.after).segments
        where segment.kind != .removed {
            var piece = AttributedString(segment.text)
            if segment.kind == .added {
                piece.backgroundColor = VeloraBrand.accent.opacity(0.2)
                piece.font = .system(size: 13, weight: .semibold)
            }
            text += piece
        }
        return text
    }

    /// What a key does on the list's selection, as in a native entry list
    /// such as Keyboard › Text Replacements: ⌫ or ⌦ asks to remove the row
    /// (the row menu's Remove or Forget, confirmation included); ↑ and ↓
    /// select the neighbouring row, Home and End the first and last, Page
    /// Up and Page Down the row a page away; Return opens it, as a
    /// double-click does.
    enum RowCommand: Equatable {
        case confirmDelete(DictionaryRow)
        case select(DictionaryRow.ID)
        case open(DictionaryRow)
    }

    /// The keys the list's key handler takes, held keys repeating; every
    /// other key passes through. ⌫ isn't one: AppKit turns it into the
    /// Delete command first, so it arrives through `onDeleteCommand` as
    /// `.delete`.
    static let rowKeys: Set<KeyEquivalent> = [
        .deleteForward, .upArrow, .downArrow, .home, .end, .pageUp, .pageDown,
    ]

    /// The key that opens the selection, taken on its first press only: a
    /// held Return opens the row once, not once per autorepeat.
    static let openKeys: Set<KeyEquivalent> = [.return]

    /// Page Up and Page Down move `page` rows, the rows in view. At an end
    /// of the list, the keys that move toward it pass through, as the
    /// arrows do.
    ///
    ///     page 3:  r0 [r1] r2 r3 r4 r5 r6
    ///     Page Down → r4 · Page Up → r0 · Home → r0 · End → r6
    static func rowCommand(
        for key: KeyEquivalent, on id: DictionaryRow.ID?, in rows: [DictionaryRow], page: Int
    ) -> RowCommand? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else {
            // Nothing listed is selected: End selects the last row, the
            // arrows and the other page keys the first.
            switch key {
            case .end:
                return rows.last.map { .select($0.id) }
            case .upArrow, .downArrow, .home, .pageUp, .pageDown:
                return rows.first.map { .select($0.id) }
            default:
                return nil
            }
        }
        let last = rows.count - 1
        switch key {
        case .delete, .deleteForward:
            return .confirmDelete(rows[index])
        case .upArrow:
            return index > 0 ? .select(rows[index - 1].id) : nil
        case .downArrow:
            return index < last ? .select(rows[index + 1].id) : nil
        case .home:
            return index > 0 ? .select(rows[0].id) : nil
        case .end:
            return index < last ? .select(rows[last].id) : nil
        case .pageUp:
            return index > 0 ? .select(rows[max(index - page, 0)].id) : nil
        case .pageDown:
            return index < last ? .select(rows[min(index + page, last)].id) : nil
        case .return:
            return .open(rows[index])
        default:
            return nil
        }
    }

    /// How far Page Up and Page Down move until the list knows its height.
    static let defaultPageRows = 10

    /// The rows that fit in the scroll view's `viewport` height, at least
    /// one, from the list's (estimated) height over its `count` rows. Nil
    /// until the list has been measured.
    ///
    ///     viewport 260, rows 50 pt tall  →  5
    static func pageRows(viewport: CGFloat, listHeight: CGFloat, count: Int) -> Int? {
        guard viewport > 0, listHeight > 0, count > 0 else {
            return nil
        }
        let rowHeight = listHeight / CGFloat(count)
        return max(1, Int(viewport / rowHeight))
    }

    /// The row the list selects as it takes focus: the selection while it
    /// is still listed, else the first row, so focus always shows on a row.
    static func selectionOnFocus(_ selected: DictionaryRow.ID?, in rows: [DictionaryRow]) -> DictionaryRow.ID? {
        if let selected, rows.contains(where: { $0.id == selected }) {
            return selected
        }
        return rows.first?.id
    }

    /// Whether the list shows focus: it has focus and its window is key,
    /// as the sidebar's `SidebarFocus`. A list keeps SwiftUI focus while
    /// its window resigns key; a native one then shows its selection
    /// unfocused, in grey, and doesn't scroll.
    enum ListFocus {
        case unfocused
        case focused

        init(listFocused: Bool, window: ControlActiveState) {
            self = listFocused && window == .key ? .focused : .unfocused
        }
    }

    /// Mouse events, during which focus reaching the list comes from a
    /// click on it: a press, a release, a drag or a Force Touch press.
    private static let pointerEvents: Set<NSEvent.EventType> = [
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .pressure,
    ]

    /// Whether focus reaching the list during `event`, with `buttons`
    /// (`NSEvent.pressedMouseButtons`) held, came from a click. The list
    /// takes focus on mouse-down, before the click's tap selects the row
    /// under the pointer; selecting on focus then would select the old row
    /// and scroll it into view, moving the clicked row away. A held button
    /// counts whatever the event, so one AppKit sends mid-click does too.
    static func isPointerFocus(_ event: NSEvent.EventType?, buttons: Int) -> Bool {
        if buttons != 0 {
            return true
        }
        return event.map(pointerEvents.contains) ?? false
    }

    /// Where the selection goes when the rows change, by any path (⌫, the
    /// ⋯ menu, a context menu, Make Permanent, sync, a search): it stays
    /// on its row while that row is listed, else moves to the nearest row
    /// still listed, next first. When none of its old neighbours is left
    /// (a sync that replaced every row), a focused list falls back to the
    /// first row, so it never loses its selection; a list without focus
    /// selects nothing, so a search from "a" to "z" picks no row the user
    /// didn't. Nil once nothing is left, or when nothing was selected.
    ///
    ///     old  a [b] c  d        new  a  d      →  d  (c left too)
    ///     old  a [b] c           new  x  y      →  x  focused, else nil
    static func selectionAfterChange(
        _ id: DictionaryRow.ID?, from old: [DictionaryRow], to new: [DictionaryRow], focus: ListFocus
    ) -> DictionaryRow.ID? {
        guard let id else {
            return nil
        }
        let kept = Set(new.map(\.id))
        if kept.contains(id) {
            return id
        }
        if let index = old.firstIndex(where: { $0.id == id }) {
            let next = old[(index + 1)...].first { kept.contains($0.id) }
            let previous = old[..<index].last { kept.contains($0.id) }
            if let neighbour = next ?? previous {
                return neighbour.id
            }
        }
        return focus == .focused ? new.first?.id : nil
    }

    /// The row a saved editor selects: the entry new to the rows (an add,
    /// an edit that changed the entry's key, Make Permanent…), else the
    /// edited entry, which kept its id and moved to the top. Not the edited
    /// row's old neighbour, where `selectionAfterChange` alone would go.
    static func savedRowID(
        editing: DictionaryRow.ID?, before: [DictionaryRow], after: [DictionaryRow]
    ) -> DictionaryRow.ID? {
        let existing = Set(before.map(\.id))
        if let saved = after.first(where: { !existing.contains($0.id) }) {
            return saved.id
        }
        return after.contains { $0.id == editing } ? editing : nil
    }

    /// The added entry that Make Permanent leaves for an auto-learned word
    /// promoted as `draft`: the same spelling and heard-as rule (or none),
    /// ignoring case. The one it adds, or one already there, which the
    /// promotion keeps as is.
    static func promotedRowID(_ draft: DictionaryDraft, in rows: [DictionaryRow]) -> DictionaryRow.ID? {
        rows.first {
            $0.source == .added
                && $0.writeAs.caseInsensitiveCompare(draft.writeAs) == .orderedSame
                && $0.heardAs?.lowercased() == draft.heardAs?.lowercased()
        }?.id
    }

    /// `scoped` then `filtered` for the pane's entries (added words only),
    /// run again only when the rows, the query or the scope change. The
    /// pane's body runs on every selection change, so on every arrow key,
    /// and with a query set each run makes up to four localized searches
    /// per row, 8,000 at the 2,000-row cap. The memo also hands back the
    /// same array while nothing changed, so the list's `onChange(of: rows)`
    /// compares two arrays that share storage, which is O(1), instead of
    /// walking 2,000 rows. The memo's own check is O(1) for the same reason:
    /// the model hands out the same array until it publishes new rows.
    final class FilterMemo {
        private var input: (rows: [DictionaryRow], query: String, filter: ScopeFilter)?
        private var output: [DictionaryRow] = []

        func rows(
            _ rows: [DictionaryRow], query: String, filter: ScopeFilter = .all
        ) -> [DictionaryRow] {
            if let input, input.query == query, input.filter == filter, input.rows == rows {
                return output
            }
            output = DictionarySettingsLogic.filtered(
                scoped(rows.filter { $0.source == .added }, to: filter), query: query)
            input = (rows, query, filter)
            return output
        }
    }

    /// Where a row came from, as its caption says it. Search matches this
    /// text too, so what the row reads is what finds it.
    ///
    ///     Kubectl        Found in your dictations   (the idle miner)
    ///     Sushil Kumar   From your edit             (a correction you made)
    static func sourceLabel(_ row: DictionaryRow) -> String {
        switch row.source {
        case .added:
            return row.source.rawValue
        case .learned:
            return row.isSoftCorrection ? "From your edit · Context-aware" : "From your edit"
        case .automatic:
            return "Found in your dictations"
        }
    }

    /// What "Forget learned…" can forget: the words Velora learned. Added
    /// words are removed one at a time, so they have no bulk item.
    enum BulkForget: CaseIterable {
        case learned
        case automatic

        var source: DictionarySource {
            switch self {
            case .learned: return .learned
            case .automatic: return .automatic
            }
        }
    }

    /// The choices in the "Forget learned…" dialog, named as the rows' own
    /// captions are.
    static func bulkForgetTitle(_ kind: BulkForget) -> String {
        switch kind {
        case .learned: return "Corrections from your edits"
        case .automatic: return "Words found in your dictations"
        }
    }

    /// "Keep" on an auto-learned word: add `draft` as the user's own entry
    /// (the word as found), then forget the auto copy, which also bans the miner from
    /// learning it again. Adding first means a failed step never loses the
    /// word; an identical added entry already there is kept as is.
    static func promoteAutomatic(
        _ row: DictionaryRow, as draft: DictionaryDraft, rows: [DictionaryRow],
        add: (DictionaryDraft) throws -> Void, remove: (DictionaryRow) throws -> Void
    ) throws {
        guard row.source == .automatic else {
            return
        }
        let alreadyAdded = promotedRowID(draft, in: rows) != nil
        if !alreadyAdded {
            try add(draft)
        }
        try remove(row)
    }
}

/// How the pane shows iCloud sync: four states, one line each.
///
///     ☁ Synced with iCloud  ·  ⟳ Syncing…  ·  ☁⃠ iCloud sync is off  ·  ⚠ iCloud sync problem
struct DictionarySyncPresentation: Equatable {
    enum Indicator: String, Equatable {
        case synced = "Synced with iCloud"
        case syncing = "Syncing…"
        case off = "iCloud sync is off"
        case problem = "iCloud sync problem"
    }

    let indicator: Indicator
    /// The sentence the indicator's popover opens with.
    let title: String
    let symbol: String
    let isWarning: Bool
    let isWorking: Bool
    let canRetry: Bool
    let needsAccountDecision: Bool

    init(_ status: DictionarySyncStatus) {
        switch status {
        case .idle:
            indicator = .off
            title = "Saved on this Mac"
            symbol = "icloud"
            isWarning = false
            isWorking = false
            canRetry = false
            needsAccountDecision = false
        case .syncing:
            indicator = .syncing
            title = "Syncing…"
            symbol = "icloud"
            isWarning = false
            isWorking = true
            canRetry = false
            needsAccountDecision = false
        case .synced:
            indicator = .synced
            title = "Synced with iCloud"
            symbol = "checkmark.icloud"
            isWarning = false
            isWorking = false
            canRetry = false
            needsAccountDecision = false
        case .localOnly:
            indicator = .off
            title = "Saved on this Mac. iCloud Drive is unavailable"
            symbol = "icloud.slash"
            isWarning = false
            isWorking = false
            canRetry = true
            needsAccountDecision = false
        case .waitingForDownload:
            indicator = .syncing
            title = "Waiting for iCloud download…"
            symbol = "icloud.and.arrow.down"
            isWarning = false
            isWorking = true
            canRetry = false
            needsAccountDecision = false
        case .accountChanged:
            indicator = .problem
            title = "Apple Account changed. Choose what to keep"
            symbol = "person.crop.circle.badge.exclamationmark"
            isWarning = true
            isWorking = false
            canRetry = false
            needsAccountDecision = true
        case .error(let message):
            indicator = .problem
            title = message
            symbol = "exclamationmark.icloud"
            isWarning = true
            isWorking = false
            canRetry = true
            needsAccountDecision = false
        }
    }
}

/// The modes a word or rule can be limited to, and how an entry's scope
/// reads: the mode's icon and name, or a quiet "removed" when no mode has
/// that name any more.
struct DictionaryScopes: Equatable {
    struct Item: Equatable, Identifiable {
        /// The lowercased mode name: the scope's identity.
        let key: String
        let name: String
        let symbol: String
        var id: String { key }
    }

    struct Display: Equatable {
        let name: String
        let symbol: String
        /// No mode has this name: the entry is inactive until it is moved
        /// or removed.
        let removed: Bool
    }

    private(set) var items: [Item] = []

    init(modes: [Mode] = []) {
        var seen: Set<String> = []
        for mode in modes {
            let key = DictionaryScope.key(mode.name)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            items.append(Item(key: key, name: mode.name, symbol: mode.symbol))
        }
    }

    func item(forKey key: String) -> Item? { items.first { $0.key == key } }

    func display(for row: DictionaryRow) -> Display? {
        guard let mode = row.mode else { return nil }
        if let item = item(forKey: DictionaryScope.key(mode)) {
            return Display(name: item.name, symbol: item.symbol, removed: false)
        }
        return Display(name: mode, symbol: "square.dashed", removed: true)
    }

    /// The scope bar: All, Everywhere, then the modes that hold an entry, at
    /// most `limit` chips; the rest go to a More menu. A selected mode
    /// shows as a chip whether or not it holds an entry.
    func chips(
        rows: [DictionaryRow], selected: DictionarySettingsLogic.ScopeFilter, limit: Int = 6
    ) -> (visible: [Chip], overflow: [Chip]) {
        let used = Set(rows.filter { $0.source == .added }.compactMap { $0.mode.map(DictionaryScope.key) })
        var chips = [Chip(filter: .all, title: "All", symbol: nil),
                     Chip(filter: .everywhere, title: "Everywhere", symbol: "globe")]
        for item in items where used.contains(item.key) || selected == .mode(item.key) {
            chips.append(Chip(filter: .mode(item.key), title: item.name, symbol: item.symbol))
        }
        guard chips.count > limit else { return (chips, []) }
        var visible = Array(chips.prefix(limit))
        var overflow = Array(chips.dropFirst(limit))
        // The selected chip never hides in the menu: it takes the last slot.
        if let index = overflow.firstIndex(where: { $0.filter == selected }) {
            overflow.append(visible.removeLast())
            visible.append(overflow.remove(at: index))
        }
        return (visible, overflow)
    }

    struct Chip: Equatable {
        let filter: DictionarySettingsLogic.ScopeFilter
        let title: String
        let symbol: String?
    }

    /// Where `row` can go: everywhere, or any mode, except where it is.
    func moveTargets(for row: DictionaryRow) -> [(key: String?, title: String, symbol: String)] {
        let current = row.mode.map(DictionaryScope.key)
        var targets: [(key: String?, title: String, symbol: String)] = []
        if current != nil { targets.append((nil, "Everywhere", "globe")) }
        for item in items where item.key != current {
            targets.append((item.key, item.name, item.symbol))
        }
        return targets
    }
}

/// The Dictionary: Words (what Velora should spell, and what it should
/// write instead of what it hears) and Snippets, with a live test of what the
/// engine does to a sentence.
///
///     Dictionary  [ Words | Snippets ]        [Search]  [+ Add]  ⋯
///     (All) (Everywhere) (Agent) (Message) … (More ⌄)
///     ┌ Test Dictionary ─────────────────────────────────────────┐
///     ├ Learned (review) ─────────────────────────────────────────┤
///     └ Entries ──────────────────────────────────────────────────┘
struct DictionarySettingsView: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var tester: DictionaryTester
    @FocusState private var testerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var section: Page = .words
    @State private var filter: DictionarySettingsLogic.ScopeFilter
    @State private var scopes = DictionaryScopes()
    @State private var editor: EditorContext?
    @State private var pendingDelete: DictionaryRow?
    @State private var confirmation: ConfirmationRoute?
    @State private var operationError: String?
    @State private var showsSyncDetail = false
    @State private var showsAllReview = false
    @State private var newSnippetRequests = 0
    /// The selected entry: clicked, arrowed to, or just saved in the
    /// editor. The list keeps it as a native table does.
    @State private var selectedRowID: DictionaryRow.ID?
    /// Set with `selectedRowID` when a save selects its entry, so the list
    /// scrolls to it once whether or not it has focus.
    @State private var revealsSelection = false
    /// Keeps the filtered entries between bodies (see `FilterMemo`).
    @State private var filterMemo = DictionarySettingsLogic.FilterMemo()

    enum Page: String, CaseIterable, Identifiable {
        case words = "Words"
        case snippets = "Snippets"
        var id: String { rawValue }
    }

    init(
        model: SettingsModel,
        tester: DictionaryTester = DictionaryTester(),
        filter: DictionarySettingsLogic.ScopeFilter = .all,
        section: Page = .words
    ) {
        self.model = model
        _tester = StateObject(wrappedValue: tester)
        _filter = State(initialValue: filter)
        _section = State(initialValue: section)
    }

    private struct EditorContext: Identifiable {
        let id = UUID()
        let row: DictionaryRow?
    }

    private enum ConfirmationRoute: Equatable {
        case forgetLearned
        case accountReview
        case accountOverwrite(DictionaryAccountDecision)
    }

    /// Words and rules the user added, in the chosen scope, matching the search.
    private var entryRows: [DictionaryRow] {
        filterMemo.rows(model.dictionaryRows, query: query, filter: filter)
    }

    /// What Velora learned, still to keep or forget. Learned words apply
    /// everywhere, so a mode's own filter hides them.
    private var reviewRows: [DictionaryRow] {
        guard filter.modeKey == nil else { return [] }
        return DictionarySettingsLogic.filtered(
            model.dictionaryRows.filter { $0.source != .added }, query: query)
    }

    /// The header search box, as wide as History's.
    private static let searchWidth: CGFloat = 190

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // One row, centred: title, the Words | Snippets switch, then the
            // sync state, search, Add and the menu on the right.
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                PaneTitle(title: MainPane.dictionary.title)
                VeloraSegmented(
                    "Dictionary section", selection: $section,
                    options: Page.allCases.map { ($0, $0.rawValue) })
                Spacer(minLength: VeloraSpacing.s)
                if section == .words {
                    SettingsSearchBox(
                        prompt: "Search", query: $query,
                        accessibilityLabel: "Search Dictionary")
                        .frame(width: Self.searchWidth)
                }
                Button {
                    switch section {
                    case .words: editor = EditorContext(row: nil)
                    case .snippets: newSnippetRequests += 1
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.primaryCapsule)
                .keyboardShortcut("n", modifiers: .command)
                .help(section == .words ? "Add a word or heard-as correction" : "Add a snippet")
                dictionaryMenu
            }
            .frame(height: WindowShellMetrics.titleHeight)
            .padding(.bottom, VeloraSpacing.s)

            if section == .words {
                scopeBar
                    .padding(.bottom, VeloraSpacing.s)
            }

            // A failed add, a forget, an import: one banner, in view however
            // far the list is scrolled.
            if let banner = operationError ?? model.dictionaryTransferResult {
                statusBanner(banner, isError: operationError != nil)
                    .padding(.bottom, VeloraSpacing.s)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: DictionaryMetrics.sectionSpacing) {
                    switch section {
                    case .words:
                        testerCard
                        reviewCard
                        entriesCard
                    case .snippets:
                        SnippetSettingsCard(newRequests: newSnippetRequests)
                    }
                }
                .padding(.bottom, VeloraSpacing.xl)
                // Inside the content, where it can find the enclosing
                // scroll view: no scroll-bar track at idle, and "Always show
                // scroll bars" must not narrow the cards.
                .background(OverlayScrollStyle())
            }

            syncIndicator
                .padding(.top, VeloraSpacing.s)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: reloadModes)
        .onReceive(NotificationCenter.default.publisher(for: .veloraModesChanged)) { _ in
            reloadModes()
        }
        .onChange(of: filter) { _, new in
            if let key = new.modeKey { tester.mode = scopes.item(forKey: key)?.name }
        }
        .sheet(item: $editor) { context in
            DictionaryEditorSheet(
                model: model, editing: context.row, scopes: scopes,
                defaultScope: filter.modeKey.flatMap { scopes.item(forKey: $0) }
            ) { saved in
                select(saved)
            }
        }
        .modifier(DictionaryDeleteConfirmation(row: $pendingDelete) { row in
            do {
                try model.removeDictionaryEntry(row)
                operationError = nil
            } catch {
                operationError = error.localizedDescription
            }
        })
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible
        ) {
            confirmationActions
        } message: {
            Text(confirmationMessage)
        }
    }

    private func reloadModes() {
        scopes = DictionaryScopes(modes: Mode.loadAll(from: AppConfig.modesDirectory))
    }

    // MARK: Header

    /// Sync as one word in the header; the sentence, Retry and Review live in
    /// its popover.
    private var syncIndicator: some View {
        let presentation = DictionarySyncPresentation(model.dictionarySyncStatus)
        return Button {
            showsSyncDetail.toggle()
        } label: {
            HStack(spacing: DictionaryMetrics.syncGap) {
                if presentation.isWorking {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: presentation.symbol)
                        .accessibilityHidden(true)
                }
                Text(presentation.indicator.rawValue)
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .foregroundStyle(presentation.isWarning
                ? AnyShapeStyle(VeloraStatus.warningText) : AnyShapeStyle(VeloraPanel.ink3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(presentation.title)
        .accessibilityLabel("iCloud sync")
        .accessibilityValue(presentation.title)
        .veloraPopover(isPresented: $showsSyncDetail, label: "iCloud sync") {
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                Text(presentation.title)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                if presentation.needsAccountDecision {
                    Button("Review…") {
                        showsSyncDetail = false
                        confirmation = .accountReview
                    }
                    .buttonStyle(.capsule)
                } else if presentation.canRetry {
                    Button("Retry") {
                        showsSyncDetail = false
                        model.retryDictionarySync()
                    }
                    .buttonStyle(.capsule)
                }
            }
            .padding(VeloraSpacing.m)
            .frame(width: 260, alignment: .leading)
        }
    }

    /// The shared header actions menu beside Add, like Meetings'; it
    /// brings its own ellipsis capsule, tooltip and VoiceOver label.
    private var dictionaryMenu: some View {
        HeaderMenu(actions: "Dictionary actions") {
            ActionMenuItem("Import Dictionary…", symbol: "square.and.arrow.down") {
                model.importDictionary()
            }
            ActionMenuItem(
                "Export Dictionary…", symbol: "square.and.arrow.up",
                enabled: !model.dictionaryRows.isEmpty
            ) {
                model.exportDictionary()
            }
            if model.dictionaryRows.contains(where: { $0.source != .added }) {
                ActionMenuItem.divider
                ActionMenuItem("Forget learned…", symbol: "trash") {
                    confirmation = .forgetLearned
                }
            }
        }
    }

    // MARK: Scope filter

    /// All · Everywhere · the modes that hold entries, then a More menu.
    private var scopeBar: some View {
        let chips = scopes.chips(rows: model.dictionaryRows, selected: filter)
        return HStack(spacing: 6) {
            ForEach(chips.visible, id: \.filter) { chip in
                scopeChip(chip.filter, title: chip.title, symbol: chip.symbol)
            }
            if !chips.overflow.isEmpty {
                CapsuleOptionMenu(
                    "More scopes", title: "More", systemImage: "ellipsis",
                    items: chips.overflow.map { CapsuleMenuItem($0.filter, title: $0.title) },
                    selected: nil
                ) { filter = $0 }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Show entries for")
    }

    private func scopeChip(
        _ value: DictionarySettingsLogic.ScopeFilter, title: String, symbol: String?
    ) -> some View {
        let selected = filter == value
        return Button {
            filter = value
        } label: {
            HStack(spacing: DictionaryMetrics.syncGap) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                }
                Text(title).lineLimit(1)
            }
            .font(.system(size: 12, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? VeloraBrand.accent : VeloraPanel.ink2)
            .padding(.horizontal, VeloraSpacing.m)
            .frame(height: DictionaryMetrics.chipHeight)
            .background(
                RoundedRectangle(cornerRadius: DictionaryMetrics.chipHeight / 2, style: .circular)
                    .fill(selected ? VeloraPanel.accentSoft : VeloraPanel.selection))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: Test Dictionary

    private var testerCard: some View {
        GroupCard(header: "Test Dictionary") {
            HStack(spacing: VeloraSpacing.s) {
                TextField("Type what Velora might hear…", text: $tester.text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, VeloraSpacing.m)
                    .frame(height: DictionaryMetrics.testerFieldHeight)
                    .focused($testerFocused)
                    .veloraWell(radius: DictionaryMetrics.wellRadius, focused: testerFocused)
                    .accessibilityLabel("Test Dictionary")
                CapsuleOptionMenu(
                    "Test in",
                    title: tester.mode.flatMap { name in
                        scopes.item(forKey: DictionaryScope.key(name))?.name ?? name
                    } ?? "Everywhere",
                    systemImage: tester.mode.flatMap {
                        scopes.item(forKey: DictionaryScope.key($0))?.symbol
                    } ?? "globe",
                    items: [CapsuleMenuItem("", title: "Everywhere")]
                        + scopes.items.map { CapsuleMenuItem($0.name, title: $0.name) },
                    selected: tester.mode ?? ""
                ) { tester.mode = $0.isEmpty ? nil : $0 }
            }
            .padding(.horizontal, DictionaryMetrics.rowInset)
            .padding(.top, VeloraSpacing.xs)
            .padding(.bottom, VeloraSpacing.m)
            testerResult
        }
    }

    @ViewBuilder private var testerResult: some View {
        switch tester.state {
        case .idle:
            EmptyView()
        case .unavailable:
            GroupDivider()
            testerNote("The speech engine isn't running yet. Try again in a moment.")
        case .refused(let message):
            GroupDivider()
            testerNote(message)
        case .report(let report):
            GroupDivider()
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                testerLine("Heard", text: Text(report.before).foregroundColor(VeloraPanel.ink2))
                testerLine(
                    "Written",
                    text: Text(DictionarySettingsLogic.highlighted(report)))
                    .modifier(DictionaryMatchFlash(signature: report.rules))
                if report.rules.isEmpty {
                    Text("No rule applied.")
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .transition(.opacity)
                } else {
                    VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                        ForEach(Array(report.rules.enumerated()), id: \.offset) { _, rule in
                            HStack(spacing: VeloraSpacing.s) {
                                Text("“\(rule.heard)” → “\(rule.written)”")
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                ScopeTag(display: ruleScope(rule.scope), neutral: rule.scope == "global" || rule.scope == "learned")
                                Spacer(minLength: 0)
                            }
                            .transition(.asymmetric(
                                insertion: .offset(x: -6).combined(with: .opacity),
                                removal: .opacity))
                        }
                    }
                }
            }
            .animation(VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion), value: report.rules)
            .padding(.horizontal, DictionaryMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    private func testerNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink2)
            .padding(.horizontal, DictionaryMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func testerLine(_ label: String, text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.m) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(VeloraPanel.ink2)
                .frame(width: DictionaryMetrics.testerLabelWidth, alignment: .leading)
            text
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// A fired rule's scope as its tag: "global" is Everywhere, "learned"
    /// stays a word, anything else is a mode's lowercased name.
    private func ruleScope(_ scope: String) -> DictionaryScopes.Display {
        switch scope {
        case "global": return .init(name: "Everywhere", symbol: "globe", removed: false)
        case "learned": return .init(name: "Learned", symbol: "pencil.line", removed: false)
        default:
            if let item = scopes.item(forKey: scope) {
                return .init(name: item.name, symbol: item.symbol, removed: false)
            }
            return .init(name: scope, symbol: "square.dashed", removed: false)
        }
    }

    // MARK: Learned

    /// What Velora learned on its own: keep it as your own entry, or forget
    /// it. One switch turns both learners on and off.
    private var reviewCard: some View {
        let rows = reviewRows
        let shown = showsAllReview ? rows : Array(rows.prefix(DictionaryMetrics.reviewRows))
        return GroupCard(
            header: "Learned",
            headerLink: rows.count > DictionaryMetrics.reviewRows
                ? (title: showsAllReview ? "Show fewer" : "Show all \(rows.count)",
                   action: { showsAllReview.toggle() })
                : nil
        ) {
            GroupRow(
                label: "Learn automatically",
                sub: "Fixes you make and names you keep saying are added here for review."
            ) {
                Toggle("Learn automatically", isOn: learnAutomatically)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
            }
            ForEach(shown) { row in
                GroupDivider()
                ReviewRow(
                    row: row,
                    onKeep: { keep(row) },
                    onForget: { forget(row) })
            }
        }
    }

    private var learnAutomatically: Binding<Bool> {
        Binding(
            get: { model.learnFromEdits || model.vocabMining },
            set: {
                model.learnFromEdits = $0
                model.vocabMining = $0
            })
    }

    /// Keep: the word or correction becomes the user's own entry. A learned
    /// correction keeps the spelling and phrase it was learned with; an
    /// auto-learned word moves to the added words, which also stops the
    /// miner re-adding it.
    private func keep(_ row: DictionaryRow) {
        do {
            if row.source == .automatic {
                try DictionarySettingsLogic.promoteAutomatic(
                    row, as: DictionaryDraft(writeAs: row.writeAs, heardAs: nil),
                    rows: model.dictionaryRows,
                    add: { try model.addDictionaryEntry(writeAs: $0.writeAs, heardAs: $0.heardAs) },
                    remove: { try model.removeDictionaryEntry($0) })
            } else if let heard = row.heardAs {
                try model.promoteLearnedEntry(row, writeAs: row.writeAs, heardAs: heard)
            }
            operationError = nil
        } catch {
            operationError = error.localizedDescription
        }
    }

    private func forget(_ row: DictionaryRow) {
        do {
            try model.removeDictionaryEntry(row)
            operationError = nil
        } catch {
            operationError = error.localizedDescription
        }
    }

    // MARK: Entries

    /// The list's name for VoiceOver; the card's own header says "Entries".
    private static let entriesTitle = "Dictionary entries"

    /// Every added word and rule in the scope as a row.
    private var entriesCard: some View {
        GroupCard(header: "Entries", headerCaption: entriesCount) {
            entries
        }
    }

    private var entriesCount: String? {
        let count = entryRows.count
        return count == 0 ? nil : "\(count)"
    }

    @ViewBuilder private var entries: some View {
        let rows = entryRows
        if !model.dictionaryRows.contains(where: { $0.source == .added }) {
            // The Dictionary symbol (DESIGN.md §7). Adding is the header's
            // one primary, so the empty state points at it.
            ContentUnavailableView {
                Label("Teach Velora your words", systemImage: "character.book.closed")
            } description: {
                Text("Use Add for names, product terms, acronyms, or a phrase Velora often mishears.")
            }
            .padding(.vertical, VeloraSpacing.xl)
        } else if rows.isEmpty {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "Nothing in this scope", systemImage: "character.book.closed",
                    description: Text("Use Add, or pick All to see every entry."))
                    .padding(.vertical, VeloraSpacing.xl)
            } else {
                ContentUnavailableView.search(text: query)
                    .padding(.vertical, VeloraSpacing.xl)
            }
        } else {
            DictionaryEntryList(
                label: Self.entriesTitle, rows: rows, scopes: scopes,
                selection: $selectedRowID, reveal: $revealsSelection,
                onOpen: { editor = EditorContext(row: $0) },
                onEdit: { editor = EditorContext(row: $0) },
                onMove: move,
                onDelete: { pendingDelete = $0 })
        }
    }

    /// An error or a result, with a dismiss button.
    private func statusBanner(_ message: String, isError: Bool) -> some View {
        HStack(spacing: VeloraSpacing.xs) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? VeloraStatus.danger : VeloraStatus.success)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: VeloraSpacing.s)
            Button {
                operationError = nil
                model.dictionaryTransferResult = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss message")
        }
        .font(.caption)
        .padding(.horizontal, DictionaryMetrics.rowInset)
    }

    /// Selects an entry just saved and scrolls it into view.
    private func select(_ id: DictionaryRow.ID) {
        selectedRowID = id
        revealsSelection = true
    }

    /// Moves an entry to `key`'s mode, or everywhere (nil).
    private func move(_ row: DictionaryRow, to key: String?) {
        do {
            let name = try key.map { key -> String in
                guard let item = scopes.item(forKey: key) else { throw DictionaryValidationError.invalidEntry }
                return item.name
            }
            try model.dictionary.update(
                id: row.id, writeAs: row.writeAs, heardAs: row.heardAs, mode: name)
            operationError = nil
        } catch {
            operationError = error.localizedDescription
        }
    }

    // MARK: Confirmations

    private var confirmationTitle: String {
        switch confirmation {
        case .forgetLearned: return "Forget learned words?"
        case .accountReview: return "Your Apple Account changed"
        case .accountOverwrite(.keepLocal): return "Replace the iCloud dictionary?"
        case .accountOverwrite(.useCloud): return "Replace this Mac’s dictionary?"
        case .accountOverwrite(.merge): return "Merge both dictionaries?"
        case nil: return ""
        }
    }

    private var confirmationMessage: String {
        switch confirmation {
        case .forgetLearned:
            return "Velora removes them from every synced Mac. Words you added stay."
        case .accountReview:
            return "Merge keeps both dictionaries. Choosing either single copy replaces the other; nothing crosses Apple Accounts until you confirm."
        case .accountOverwrite(.keepLocal):
            return "The dictionary already stored in the new Apple Account’s iCloud Drive will be replaced by this Mac’s copy."
        case .accountOverwrite(.useCloud):
            return "This Mac’s dictionary from the previous Apple Account will be replaced by the new account’s iCloud copy."
        case .accountOverwrite(.merge):
            return "Velora will preserve terms from both copies."
        case nil: return ""
        }
    }

    @ViewBuilder private var confirmationActions: some View {
        switch confirmation {
        case .forgetLearned:
            ForEach(DictionarySettingsLogic.BulkForget.allCases, id: \.self) { kind in
                Button(
                    DictionarySettingsLogic.bulkForgetTitle(kind), role: .destructive
                ) {
                    do {
                        try model.clearDictionaryEntries(kind.source)
                        operationError = nil
                    } catch {
                        operationError = error.localizedDescription
                    }
                    confirmation = nil
                }
                .disabled(!model.dictionaryRows.contains { $0.source == kind.source })
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        case .accountReview:
            Button("Merge both dictionaries") {
                model.resolveDictionaryAccountChange(.merge)
                confirmation = nil
            }
            Button("Replace iCloud with This Mac…", role: .destructive) {
                showAccountOverwrite(.keepLocal)
            }
            Button("Replace This Mac with iCloud…", role: .destructive) {
                showAccountOverwrite(.useCloud)
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        case .accountOverwrite(let decision):
            Button("Replace", role: .destructive) {
                model.resolveDictionaryAccountChange(decision)
                confirmation = nil
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        case nil:
            EmptyView()
        }
    }

    private func showAccountOverwrite(_ decision: DictionaryAccountDecision) {
        confirmation = nil
        DispatchQueue.main.async { confirmation = .accountOverwrite(decision) }
    }
}

/// A learned correction or an auto-learned word, to keep or forget.
///
///     ✎  Sushil Kumar                          [ Keep ]  Forget
///        When Velora hears “social kumar” · From your edit
private struct ReviewRow: View {
    let row: DictionaryRow
    let onKeep: () -> Void
    let onForget: () -> Void

    var body: some View {
        DictionaryRowLayout(title: row.writeAs, caption: DictionarySettingsLogic.caption(row)) {
            HStack(spacing: VeloraSpacing.m) {
                Button("Keep", action: onKeep)
                    .buttonStyle(.capsule)
                    .accessibilityLabel("Keep \(row.writeAs)")
                Button("Forget", action: onForget)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeloraBrand.accent)
                    .accessibilityLabel("Forget \(row.writeAs)")
            }
        }
    }
}

/// The row the Dictionary and Snippets lists share: the word in 13.5 pt semibold over a 12 pt ink2
/// caption on the left, a trailing control, 9 pt above and below.
struct DictionaryRowLayout<Trailing: View>: View {
    let title: String
    let caption: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                if let caption {
                    Text(caption)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: VeloraSpacing.s)
            trailing
        }
        .padding(.horizontal, DictionaryMetrics.rowInset)
        .padding(.vertical, DictionaryMetrics.rowPadding)
        .frame(maxWidth: .infinity, minHeight: DictionaryMetrics.rowHeight, alignment: .leading)
    }
}

/// The badge naming where a rule applies: the mode's own colour, a warm
/// one once the mode is gone, a neutral one for Everywhere and Learned. An
/// entry for Everywhere has no display, so it carries no badge.
private struct ScopeTag: View {
    let display: DictionaryScopes.Display?
    var neutral = false

    var body: some View {
        if let display {
            VeloraBadge(display.name, tint: tint(display))
        }
    }

    private func tint(_ display: DictionaryScopes.Display) -> Color? {
        if display.removed { return VeloraPanel.warmInk }
        return neutral ? nil : VeloraTileColor.mode(named: display.name)
    }
}

// Test seam: internal so Selftest can confirm a remove the way the pane does.
/// The confirmation before a row is removed, from ⌫, ⌦, the ⋯ menu or a
/// context menu: "Remove" for entries the user added, "Forget" for learned
/// ones. `remove` runs on the destructive button only.
struct DictionaryDeleteConfirmation: ViewModifier {
    @Binding var row: DictionaryRow?
    let remove: (DictionaryRow) -> Void

    func body(content: Content) -> some View {
        content.alert(item: $row) { row in
            Alert(
                title: Text("\(Self.verb(row)) “\(row.writeAs)”?"),
                message: Text(Self.message(row)),
                primaryButton: .destructive(Text(Self.verb(row))) {
                    remove(row)
                },
                secondaryButton: .cancel())
        }
    }

    private static func verb(_ row: DictionaryRow) -> String {
        row.source == .added ? "Remove" : "Forget"
    }

    private static func message(_ row: DictionaryRow) -> String {
        switch row.source {
        case .added: return "Velora will stop using this spelling and any heard-as rule."
        case .learned: return "Velora will forget this correction on all synced Macs."
        case .automatic: return "Velora will remove this word from your dictionary."
        }
    }
}

/// Card geometry, matched to Home's and Modes' rows.
enum DictionaryMetrics {
    /// Body spacing between cards, as on Home and Stats.
    static let sectionSpacing: CGFloat = 18
    /// Leading and trailing inset of a row inside a `GroupCard` (`GroupRow`'s),
    /// which is also where the card's footer text starts.
    static let rowInset: CGFloat = 14
    /// A focused row's accent tint, inset from the card's edges like a
    /// selected row in an inset list.
    static let focusTint: Double = 0.14
    static let focusStroke: CGFloat = 2
    static let focusInset: CGFloat = 4
    /// The selection while the list doesn't have focus: the grey a native
    /// list keeps on its selection while another control has focus.
    static let selectedFill = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    /// Side of the ⋯ button, and of the slot it keeps in the row.
    static let actionsSize: CGFloat = 24
    /// The ⋯ symbol's size: SwiftUI's default body size on macOS.
    static let actionsSymbolSize: CGFloat = 13
    /// A scope chip and a row's scope tag.
    static let chipHeight: CGFloat = 28
    static let rowPadding: CGFloat = 9
    /// The Add / Edit sheet's height; its width is 440.
    static let sheetHeight: CGFloat = 320
    static let rowHeight: CGFloat = 54
    /// Gap between a small symbol and its word (4 pt, `VeloraSpacing.xs`).
    static let syncGap: CGFloat = 4
    static let testerFieldHeight: CGFloat = 32
    /// Radius of a field well (`veloraWell`'s default, written out).
    static let wellRadius: CGFloat = 8
    static let testerLabelWidth: CGFloat = 52
    /// Learned words shown before "Show all".
    static let reviewRows = 4
}

/// How a row shows the list's selection: the focus mark while the list
/// has focus; unfocused, a grey tint, as in a native list.
enum DictionaryRowState {
    case plain
    case selected
    case focused
}

// Test seam: internal so Selftest can drive the real list in a window.
/// The Entries list, keyed like a native table. Focus sits on the list,
/// not on a row, and the selection is plain state, so it outlives the lazy
/// stack dropping rows scrolled out of view, and nothing ever moves focus
/// in from elsewhere (the search box, a sheet).
///
///     Tab ──▶ ┌ Kubectl       ┐ ◀─ the selection while listed, else the first row
///             │▐Sushil Kumar ▌│  ↑ ↓ Home End Page Up/Down select, scroll into view,
///             │               │  move VoiceOver
///             └ Velora        ┘  ⌫ ⌦ remove, confirmed · ⏎ edit
struct DictionaryEntryList: View {
    /// The list's name for VoiceOver: the card's title, which VoiceOver
    /// skips so it isn't read twice.
    let label: String
    let rows: [DictionaryRow]
    let scopes: DictionaryScopes
    @Binding var selection: DictionaryRow.ID?
    /// Set to scroll the selection into view once, with or without focus,
    /// as after a save in the editor. The list clears it.
    @Binding var reveal: Bool
    let onOpen: (DictionaryRow) -> Void
    let onEdit: (DictionaryRow) -> Void
    let onMove: (DictionaryRow, String?) -> Void
    let onDelete: (DictionaryRow) -> Void
    /// Test seam: each built row's window frame, and nil once the lazy
    /// stack drops the row. The app passes none, so its rows carry no
    /// geometry observer.
    var rowFrame: ((DictionaryRow.ID, CGRect?) -> Void)?

    @FocusState private var listFocused: Bool
    @Environment(\.controlActiveState) private var windowState
    /// The row VoiceOver is on. The arrows move it with the selection, and
    /// VoiceOver moving it moves the selection, so ⌫ removes the row
    /// VoiceOver just read.
    @AccessibilityFocusState private var spokenRow: DictionaryRow.ID?
    /// How far Page Up and Page Down move: the rows in view, nil until
    /// measured.
    @State private var pageRows: Int?

    /// Focus as the list shows it: only in the key window. The selection's
    /// accent mark, scrolling to it and VoiceOver following it all need it.
    private var focus: DictionarySettingsLogic.ListFocus {
        DictionarySettingsLogic.ListFocus(listFocused: listFocused, window: windowState)
    }

    var body: some View {
        ScrollViewReader { proxy in
            // Lazy: an import can bring DictionaryDocument.maximumEntries
            // (2,000) rows, each with an AppKit menu, and only rows near the
            // visible ones are built.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    // The ForEach ID is the row's scroll ID. The divider sits
                    // inside the row's stack, as in MeetingRowList: as a
                    // sibling it was what `scrollTo` revealed.
                    VStack(alignment: .leading, spacing: 0) {
                        if index > 0 {
                            GroupDivider()
                        }
                        DictionarySettingsRow(
                            row: item, scopes: scopes, state: state(of: item.id), spokenRow: $spokenRow,
                            onOpen: { onOpen(item) },
                            onEdit: { onEdit(item) },
                            onMove: { onMove(item, $0) },
                            onDelete: { onDelete(item) })
                            // A click selects the row and focuses the list
                            // at once, without waiting out a double-click.
                            .simultaneousGesture(TapGesture().onEnded {
                                selection = item.id
                                listFocused = true
                            })
                    }
                    .modifier(DictionaryRowFrameReport(id: item.id, report: rowFrame))
                }
            }
            // A page for Page Up and Page Down: the rows that fit in the
            // scroll view, from the stack's estimated height.
            .onGeometryChange(for: Int?.self) { geometry in
                DictionarySettingsLogic.pageRows(
                    viewport: geometry.bounds(of: .scrollView)?.height ?? 0,
                    listHeight: geometry.size.height, count: rows.count)
            } action: { page in
                pageRows = page
            }
            // One named group for VoiceOver, holding two elements per row:
            // the row and its ⋯ button.
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            // The list is one Tab stop. AppKit turns ⌫ into the Delete
            // command before any key handler sees it. Return opens on its
            // first press only, so a held Return opens the row once.
            .focusable(interactions: .edit)
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: DictionarySettingsLogic.rowKeys) { press in
                handle(press.key)
            }
            .onKeyPress(keys: DictionarySettingsLogic.openKeys, phases: .down) { press in
                handle(press.key)
            }
            .onDeleteCommand {
                _ = handle(.delete)
            }
            // Keep the selection in view as the keys move it. Only with
            // focus in the key window: a sync or a search that moves the
            // selection leaves the view where the user scrolled it.
            .onChange(of: selection) { _, id in
                guard focus == .focused, let id else {
                    return
                }
                proxy.scrollTo(id)
            }
            // A save in the editor scrolls to its entry, focus or not. The
            // list may appear with a reveal already set (the first add, or
            // one under a search with no results), so it answers that too;
            // left set, the next save's reveal would change nothing.
            .onChange(of: reveal, initial: true) { _, revealing in
                guard revealing else {
                    return
                }
                reveal = false
                if let target = selection {
                    // A save can insert the row in this same update. Its
                    // scroll ID is registered only after the lazy stack has
                    // reconciled the new rows; scrolling here loses the request.
                    DispatchQueue.main.async {
                        guard selection == target else { return }
                        proxy.scrollTo(target)
                    }
                }
            }
            // Tabbing in shows focus on a row: the selection, else the first
            // row. A click focuses the list too, on mouse-down, before its
            // tap selects the row under the pointer; selecting here then
            // would pick the old row and scroll the clicked one away.
            .onChange(of: listFocused) { _, focused in
                let isPointer = DictionarySettingsLogic.isPointerFocus(
                    NSApp?.currentEvent?.type, buttons: NSEvent.pressedMouseButtons)
                guard focused, !isPointer,
                      let target = DictionarySettingsLogic.selectionOnFocus(selection, in: rows) else {
                    return
                }
                selection = target
                spokenRow = target
                proxy.scrollTo(target)
            }
            .onChange(of: spokenRow) { _, id in
                guard focus == .focused, let id else {
                    return
                }
                selection = id
            }
        }
        // A selected row that leaves by any path (⌫, a menu, Make Permanent,
        // sync, a search) hands the selection to its nearest listed
        // neighbour, and VoiceOver goes with it. Focus stays where it is.
        .onChange(of: rows) { old, new in
            let next = DictionarySettingsLogic.selectionAfterChange(
                selection, from: old, to: new, focus: focus)
            guard next != selection else {
                return
            }
            selection = next
            if focus == .focused {
                spokenRow = next
            }
        }
        // ⌫'s confirmation is a sheet, so the window isn't key when its
        // Remove moves the selection; VoiceOver catches up as the window
        // takes key back with the list still focused.
        .onChange(of: windowState) { _, state in
            guard state == .key, listFocused, let selection else {
                return
            }
            spokenRow = selection
        }
    }

    private func state(of id: DictionaryRow.ID) -> DictionaryRowState {
        guard id == selection else {
            return .plain
        }
        return focus == .focused ? .focused : .selected
    }

    /// Runs a key pressed on the focused list: ⌫ or ⌦ opens the same
    /// confirmation as the row menu's Remove or Forget, an arrow or a page
    /// key moves the selection and VoiceOver with it, and Return opens the
    /// selected row.
    private func handle(_ key: KeyEquivalent) -> KeyPress.Result {
        let page = pageRows ?? DictionarySettingsLogic.defaultPageRows
        guard let command = DictionarySettingsLogic.rowCommand(for: key, on: selection, in: rows, page: page) else {
            return .ignored
        }
        switch command {
        case .confirmDelete(let target):
            onDelete(target)
        case .select(let id):
            selection = id
            spokenRow = id
        case .open(let target):
            onOpen(target)
        }
        return .handled
    }
}

/// Reports a row's window frame to `DictionaryEntryList.rowFrame`, and nil
/// once the lazy stack drops the row. With no seam (the app) the row
/// carries no geometry observer at all, as with Modes' `RowFrameReport`.
private struct DictionaryRowFrameReport: ViewModifier {
    let id: DictionaryRow.ID
    let report: ((DictionaryRow.ID, CGRect?) -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let report {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    report(id, frame)
                }
                .onDisappear {
                    report(id, nil)
                }
        } else {
            content
        }
    }
}

/// One entry. VoiceOver and Voice Control see exactly two elements:
///
///     ┌───────────────────────────────────────────────────┐
///     │ Kubectl                              AGENT   ⋯  │
///     │    When Velora hears “cube control”               │
///     └───────────────────────────────────────────────────┘
///      └─ the row: a button named for the word, its      └─ "Actions for Kubectl"
///         caption as value, every ⋯ action on it
private struct DictionarySettingsRow: View {
    let row: DictionaryRow
    let scopes: DictionaryScopes
    let state: DictionaryRowState
    /// The list's VoiceOver focus, which lands on this row at its id.
    let spokenRow: AccessibilityFocusState<DictionaryRow.ID?>.Binding
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onMove: (String?) -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var scope: DictionaryScopes.Display? { scopes.display(for: row) }

    /// The ⋯ button shows on the hovered or focused row only, so a long
    /// list isn't a column of identical buttons; right-click and the row's
    /// accessibility actions have the same actions.
    private var showsMenu: Bool {
        isHovered || state == .focused
    }

    var body: some View {
        // The trailing slot keeps the ⋯ button's room; the button sits over
        // it (below), outside the row's accessibility element.
        DictionaryRowLayout(title: row.writeAs, caption: caption) {
            HStack(spacing: VeloraSpacing.s) {
                ScopeTag(display: scope)
                Color.clear
                    .frame(width: DictionaryMetrics.actionsSize, height: DictionaryMetrics.actionsSize)
            }
        }
        .opacity(scope?.removed == true ? 0.6 : 1)
        // One button per row for VoiceOver and Voice Control: the word,
        // then its caption, pressed as Return opens it, with every ⋯
        // action, so none hides behind the hover-only button. Its texts
        // are read through it, never on their own.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.writeAs)
        .accessibilityValue(accessibilityCaption)
        .accessibilityAddTraits(state == .plain ? .isButton : [.isButton, .isSelected])
        .accessibilityAction(.default, onOpen)
        .accessibilityActions {
            Button("Edit", action: onEdit)
            ForEach(Array(scopes.moveTargets(for: row).enumerated()), id: \.offset) { _, target in
                Button("Move to \(target.title)") { onMove(target.key) }
            }
            Button("Remove", action: onDelete)
        }
        .accessibilityFocused(spokenRow, equals: row.id)
        // Hidden, the ⋯ button keeps its slot but takes no clicks (they
        // reach the row). It is never a Tab stop, since the list is one,
        // but stays enabled for VoiceOver and Voice Control. SwiftUI drops
        // a transparent view from the accessibility tree unless it is
        // marked not hidden.
        .overlay(alignment: .trailing) {
            DictionaryRowActions(label: "Actions for \(row.writeAs)", items: menuItems)
                .frame(width: DictionaryMetrics.actionsSize, height: DictionaryMetrics.actionsSize)
                .opacity(showsMenu ? 1 : 0)
                .allowsHitTesting(showsMenu)
                .accessibilityHidden(false)
                .padding(.trailing, DictionaryMetrics.rowInset)
        }
        .background(focusMark)
        // The whole row takes the double-click, blank space included.
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        // Right-click shows the ⋯ menu itself, not a second one to keep.
        .contextMenu { ForEach(Array(menuItems.enumerated()), id: \.offset) { _, item in menuEntry(item) } }
        .onTapGesture(count: 2, perform: onOpen)
    }

    /// One ⋯ item as a context-menu entry: a button, or a submenu of buttons.
    @ViewBuilder private func menuEntry(_ item: DictionaryRowActions.Item) -> some View {
        if item.children.isEmpty {
            menuButton(item)
        } else {
            Menu {
                ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in menuButton(child) }
            } label: {
                Label(item.title, systemImage: item.symbol ?? "circle")
            }
        }
    }

    private func menuButton(_ item: DictionaryRowActions.Item) -> some View {
        Button(role: item.isDestructive ? .destructive : nil, action: item.action) {
            Label(item.title, systemImage: item.symbol ?? "circle")
        }
    }

    /// The selection, inset from the card like a selected row in an inset
    /// list. With focus, an accent tint with a 2 pt accent edge: the edge
    /// gives the 3:1 contrast a focus indicator needs; the tint alone falls
    /// short. Without focus, a grey tint.
    @ViewBuilder private var focusMark: some View {
        let shape = RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous)
        switch state {
        case .focused:
            shape
                .fill(VeloraBrand.accent.opacity(DictionaryMetrics.focusTint))
                .overlay(shape.strokeBorder(VeloraBrand.accent, lineWidth: DictionaryMetrics.focusStroke))
                .padding(.horizontal, DictionaryMetrics.focusInset)
        case .selected:
            shape
                .fill(DictionaryMetrics.selectedFill)
                .padding(.horizontal, DictionaryMetrics.focusInset)
        case .plain:
            EmptyView()
        }
    }

    /// The ⋯ menu: Edit…, Move to (everywhere or a mode), then Remove.
    private var menuItems: [DictionaryRowActions.Item] {
        var items: [DictionaryRowActions.Item] = [
            .init(title: "Edit…", symbol: "pencil", action: onEdit),
        ]
        let targets = scopes.moveTargets(for: row)
        if !targets.isEmpty {
            items.append(.init(
                title: "Move to", symbol: "arrow.right.circle",
                children: targets.map { target in
                    .init(title: target.title, symbol: target.symbol, action: { onMove(target.key) })
                }))
        }
        items.append(.init(title: "Remove", symbol: "trash", isDestructive: true, action: onDelete))
        return items
    }

    /// "When Velora hears “social kumar”", and a quiet note when the mode
    /// this entry is limited to no longer exists.
    private var caption: String? {
        let text = DictionarySettingsLogic.caption(row)
        guard scope?.removed == true else { return text }
        return [text, "Mode removed, inactive"].compactMap { $0 }.joined(separator: " · ")
    }

    private var accessibilityCaption: String {
        [caption, scope.map { "Only in \($0.name)" }].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A row's ⋯ button: an AppKit pull-down rather than SwiftUI's `Menu`,
/// which VoiceOver names for its symbol ("More") whatever label it gets,
/// and which stays a Full Keyboard Access Tab stop while hidden. This one
/// is named "Actions for <word>" and refuses first responder, so the list
/// stays the one Tab stop, yet stays enabled for VoiceOver and Voice
/// Control to press.
private struct DictionaryRowActions: NSViewRepresentable {
    struct Item {
        let title: String
        let symbol: String?
        var children: [Item] = []
        var isDestructive = false
        var action: () -> Void = {}

        /// The actions under this item, depth first; a plain item is its own.
        var actions: [() -> Void] {
            children.isEmpty ? [action] : children.flatMap(\.actions)
        }

        var titles: [String] {
            [title] + children.flatMap(\.titles)
        }
    }

    let label: String
    let items: [Item]

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.refusesFirstResponder = true
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.actions = items.flatMap(\.actions)

        // Rebuild the menu only when what it shows changes: SwiftUI updates
        // the button on every hover, and the menu may be open then.
        let shown = [label] + items.flatMap(\.titles)
        guard coordinator.shown != shown else {
            return
        }
        coordinator.shown = shown
        button.menu = menu(target: coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: DictionaryMetrics.actionsSize, height: DictionaryMetrics.actionsSize)
    }

    /// A pull-down shows its first item as the button's face: here the ⋯
    /// symbol, whose description is the name VoiceOver reads for the button.
    private func menu(target: Coordinator) -> NSMenu {
        let menu = NSMenu()
        let symbolSize = NSImage.SymbolConfiguration(pointSize: DictionaryMetrics.actionsSymbolSize, weight: .regular)
        let face = NSMenuItem()
        face.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: label)?
            .withSymbolConfiguration(symbolSize)
        menu.addItem(face)
        var tag = 0
        for item in items {
            menu.addItem(entry(for: item, tag: &tag, target: target))
        }
        return menu
    }

    /// One menu item; a plain item's tag indexes the coordinator's actions,
    /// in the order `Item.actions` lists them.
    private func entry(for item: Item, tag: inout Int, target: Coordinator) -> NSMenuItem {
        let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
        entry.image = item.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        guard !item.children.isEmpty else {
            entry.action = #selector(Coordinator.run(_:))
            entry.target = target
            entry.tag = tag
            tag += 1
            return entry
        }
        let submenu = NSMenu()
        for child in item.children {
            submenu.addItem(self.entry(for: child, tag: &tag, target: target))
        }
        entry.submenu = submenu
        return entry
    }

    /// Runs a menu item's action. The actions are refreshed on every update
    /// while the menu is kept, so an item always acts on the current row.
    final class Coordinator: NSObject {
        fileprivate var actions: [() -> Void] = []
        fileprivate var shown: [String] = []

        @objc fileprivate func run(_ sender: NSMenuItem) {
            guard actions.indices.contains(sender.tag) else {
                return
            }
            actions[sender.tag]()
        }
    }
}

// Test seam: internal so the snapshot harness can render the sheet.
/// Add or edit one word or rule, and choose where it applies.
struct DictionaryEditorSheet: View {
    @ObservedObject var model: SettingsModel
    let editing: DictionaryRow?
    let scopes: DictionaryScopes
    /// Where a new entry starts: the mode the pane is filtered to.
    let defaultScope: DictionaryScopes.Item?
    /// Selects the saved entry in the list.
    let onSave: (DictionaryRow.ID) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var writeAs: String
    @State private var heardAs: String
    /// The lowercased mode name, or "" for everywhere.
    @State private var scopeKey: String
    @State private var errorMessage: String?

    private enum Field { case writeAs, heardAs }

    init(
        model: SettingsModel, editing: DictionaryRow?, scopes: DictionaryScopes,
        defaultScope: DictionaryScopes.Item?,
        onSave: @escaping (DictionaryRow.ID) -> Void
    ) {
        self.model = model
        self.editing = editing
        self.scopes = scopes
        self.defaultScope = defaultScope
        self.onSave = onSave
        _writeAs = State(initialValue: editing?.writeAs ?? "")
        _heardAs = State(initialValue: editing?.heardAs ?? "")
        _scopeKey = State(initialValue: editing?.mode.map(DictionaryScope.key) ?? defaultScope?.key ?? "")
    }

    private var draft: DictionaryDraft {
        DictionaryDraft(writeAs: writeAs, heardAs: heardAs)
    }

    /// Every mode, plus the one this entry already belongs to when no mode
    /// has that name any more, so editing it keeps its scope.
    private var choices: [(key: String, title: String, symbol: String)] {
        var list: [(key: String, title: String, symbol: String)] = [("", "Everywhere", "globe")]
        list += scopes.items.map { ($0.key, "Only in \($0.name)", $0.symbol) }
        if let mode = editing?.mode, scopes.item(forKey: DictionaryScope.key(mode)) == nil {
            list.append((DictionaryScope.key(mode), "Only in \(mode) (removed)", "square.dashed"))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            Text(editing == nil ? "Add to Dictionary" : "Edit Dictionary Entry")
                .font(VeloraFont.serif(20))
                .tracking(-0.2)

            GroupCard {
                fieldRow("Write as") {
                    TextField("", text: $writeAs, prompt: Text("Sushil Kumar"))
                        .focused($focusedField, equals: .writeAs)
                        .onSubmit(save)
                        .accessibilityLabel("Write as")
                }
                GroupDivider()
                fieldRow("When Velora hears") {
                    TextField("", text: $heardAs, prompt: Text("Optional, e.g. social kumar"))
                        .focused($focusedField, equals: .heardAs)
                        .onSubmit(save)
                        .accessibilityLabel("When Velora hears")
                }
                GroupDivider()
                GroupRow(label: "Use") {
                    CapsuleOptionMenu(
                        "Use",
                        title: currentChoice.title,
                        systemImage: currentChoice.symbol,
                        items: choices.map { CapsuleMenuItem($0.key, title: $0.title) },
                        selected: scopeKey
                    ) { scopeKey = $0 }
                }
            }

            if let warning = draft.riskWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraStatus.warningText)
            }
            if let errorMessage {
                // Only the symbol is red, as in the pane's banner:
                // systemRed text is under 4.5:1 on a light sheet.
                Label {
                    Text(errorMessage)
                        .foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(VeloraStatus.danger)
                }
                .font(.system(size: 12))
            }

            Spacer(minLength: 0)

            HStack(spacing: VeloraSpacing.s) {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.capsule)
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add" : "Save") { save() }
                    .buttonStyle(.primaryCapsule)
                    .keyboardShortcut(.defaultAction)
                    .disabled(writeAs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(VeloraSpacing.l)
        .frame(width: 440, height: DictionaryMetrics.sheetHeight)
        .background(VeloraPanel.canvas)
        .tint(VeloraBrand.accent)
        .onAppear { focusedField = .writeAs }
        .onChange(of: writeAs) { _, _ in errorMessage = nil }
        .onChange(of: heardAs) { _, _ in errorMessage = nil }
    }

    /// A label over a field in a well, with a card row's inset.
    private func fieldRow<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(VeloraPanel.ink2)
                .accessibilityHidden(true)
            field()
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, VeloraSpacing.s)
                .frame(height: DictionaryMetrics.testerFieldHeight)
                .veloraWell(radius: DictionaryMetrics.wellRadius)
        }
        .padding(.horizontal, DictionaryMetrics.rowInset)
        .padding(.vertical, VeloraSpacing.s)
    }

    private var currentChoice: (key: String, title: String, symbol: String) {
        choices.first { $0.key == scopeKey } ?? choices[0]
    }

    /// The scope's name as stored: the mode's own spelling.
    private var scopeName: String? {
        guard !scopeKey.isEmpty else { return nil }
        if let item = scopes.item(forKey: scopeKey) { return item.name }
        if let mode = editing?.mode, DictionaryScope.key(mode) == scopeKey { return mode }
        return nil
    }

    private func save() {
        do {
            let valid = try draft.validated()
            let before = model.dictionaryRows
            if let editing {
                try model.dictionary.update(
                    id: editing.id, writeAs: valid.writeAs, heardAs: valid.heardAs, mode: scopeName)
            } else {
                _ = try model.dictionary.add(
                    writeAs: valid.writeAs, heardAs: valid.heardAs, mode: scopeName)
            }
            // The model's rows are already updated. Select the saved entry:
            // new (an add, a changed key) or moved to the top.
            let after = model.dictionaryRows
            if let saved = DictionarySettingsLogic.savedRowID(editing: editing?.id, before: before, after: after) {
                onSave(saved)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// The tester's "Written" line when a rule starts firing (or a different
/// one does): an accent wash rises behind the line and fades, so the eye
/// lands on the change as it is typed. Nothing moves under reduced motion;
/// the inline highlight still marks the words.
private struct DictionaryMatchFlash: ViewModifier {
    let signature: [DictionaryTester.Rule]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lit = false

    private static let hold: TimeInterval = 0.5

    func body(content: Content) -> some View {
        content
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                    .fill(VeloraPanel.accentSoft)
                    .opacity(lit ? 1 : 0))
            .padding(.vertical, -3)
            .padding(.horizontal, -6)
            .onChange(of: signature) { old, new in
                guard !reduceMotion, !new.isEmpty, new != old else { return }
                withAnimation(VeloraMotion.quick) { lit = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.hold) {
                    withAnimation(VeloraMotion.standard) { lit = false }
                }
            }
    }
}
