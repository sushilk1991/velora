import AppKit
import Combine
import SwiftUI

/// The panes of the one "Velora" window, in sidebar order: five content
/// panes, then Settings below a divider. Settings owns its own sections.
enum MainPane: String, CaseIterable, Identifiable {
    case modes, history, stats, dictionary, meetings, settings

    /// The five content panes reachable via View › ⌘1–⌘5. Settings is reached
    /// via ⌘, in the App menu (and ↑/↓ or click in the sidebar).
    static let contentPanes: [MainPane] = [.modes, .history, .stats, .dictionary, .meetings]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .modes: return L10n.text("Modes")
        case .history: return L10n.text("History")
        case .stats: return L10n.text("Stats")
        case .dictionary: return L10n.text("Dictionary")
        case .meetings: return L10n.text("Meetings")
        case .settings: return L10n.text("Settings")
        }
    }

    /// The colour of the pane's sidebar tile.
    var tint: Color {
        switch self {
        case .modes: return VeloraTileColor.modes
        case .history: return VeloraTileColor.history
        case .stats: return VeloraTileColor.stats
        case .dictionary: return VeloraTileColor.dictionary
        case .meetings: return VeloraTileColor.meetings
        case .settings: return VeloraTileColor.settings
        }
    }

    /// The key hint on the row's trailing edge (⌘1–⌘5 and ⌘,).
    var shortcutHint: String {
        switch self {
        case .modes: return "⌘1"
        case .history: return "⌘2"
        case .stats: return "⌘3"
        case .dictionary: return "⌘4"
        case .meetings: return "⌘5"
        case .settings: return "⌘,"
        }
    }

    /// White symbols on the pane's tile.
    var symbol: String {
        switch self {
        case .modes: return "slider.horizontal.3"
        case .history: return "clock.arrow.circlepath"
        case .stats: return "chart.bar.xaxis"
        case .dictionary: return "character.book.closed"
        case .meetings: return "person.2.wave.2"
        case .settings: return "gearshape"
        }
    }

    /// The pane ↑ or ↓ reaches from this one in the sidebar. The ends stop
    /// rather than wrap, as Finder's and Notes' sidebars do.
    func moved(_ direction: MoveCommandDirection) -> MainPane {
        let panes = Self.allCases
        guard let index = panes.firstIndex(of: self) else {
            return self
        }

        switch direction {
        case .up:
            return panes[max(index - 1, 0)]
        case .down:
            return panes[min(index + 1, panes.count - 1)]
        default:
            return self
        }
    }
}

/// Sidebar selection shared between the window controller (deep links from
/// the menubar/HUD) and the SwiftUI shell. `pane` stays optional for API
/// stability; `current` resolves nil to Modes, the pane a fresh window opens on.
final class MainWindowSelection: ObservableObject {
    @Published var pane: MainPane? = .modes
    /// The Settings section to scroll to; the page clears it once it has.
    @Published var settingsSection: SettingsSection?

    /// The Modes pane's model while it shows. It can hold a switch while
    /// a mode has unsaved edits, and switches once the user answers.
    weak var openModes: ModesViewModel?

    var current: MainPane { pane ?? .modes }

    /// Every switch: a sidebar click, ⌘1–⌘5, ⌘,, Open Velora and deep links
    /// (`MainWindowController.show(selecting:)`). Switches unless the open
    /// pane holds it.
    func request(_ target: MainPane) {
        guard target != current else {
            return
        }

        if let openModes, !openModes.requestLeave({ [weak self] in self?.pane = target }) {
            return
        }

        pane = target
    }

    /// Switches to the Settings pane and optionally scrolls to a section.
    /// Leaving Modes with unsaved edits goes through the same leave guard.
    func requestSettings(_ section: SettingsSection? = nil) {
        if current == .settings {
            if let section { settingsSection = section }
            return
        }
        if let openModes, !openModes.requestLeave({ [weak self] in
            if let section { self?.settingsSection = section }
            self?.pane = .settings
        }) {
            return
        }
        if let section { settingsSection = section }
        pane = .settings
    }
}

/// App actions the main window triggers but does not own. Injected by the
/// AppDelegate so the window never reaches for a global.
struct MainWindowActions {
    /// Opens the first-run setup assistant (Settings › Advanced › Tools).
    var openSetupAssistant: () -> Void = {}
}

/// A shell window that opens with nothing focused. On every order-in AppKit
/// makes a responder-less window's first text field first responder and
/// selects all its text, so one keystroke replaced a mode's whole Name.
/// Clearing the responder right after a hidden window orders in undoes
/// that; Tab still reaches the fields, and re-showing a visible window keeps
/// whatever the user is editing.
private final class ShellWindow: NSWindow {
    override func orderFrontRegardless() {
        clearingFocus { super.orderFrontRegardless() }
    }

    override func orderFront(_ sender: Any?) {
        clearingFocus { super.orderFront(sender) }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        clearingFocus { super.makeKeyAndOrderFront(sender) }
    }

    private func clearingFocus(_ orderIn: () -> Void) {
        // A window coming back from the Dock keeps the field being edited.
        let wasVisible = isVisible || isMiniaturized
        orderIn()
        if !wasVisible {
            makeFirstResponder(nil)
        }
    }
}

/// The main window: a floating glass sidebar (Modes, History, Dictionary,
/// Meetings, then Settings, the engine status and the updater) beside one pane.
///
///     ┌──────────────────────────────────────────────┐
///     │ ●●●                                          │  traffic lights in the glass
///     │ ┌────────┐  Modes                  [New mode] │
///     │ │ ▒rows▒ │                                   │
///     │ │        │  pane content                     │
///     │ │ ⚙ ⌘,   │                                   │
///     │ │ ● Ready│                                   │
///     │ │ Updates│                                   │
///     │ └────────┘                                   │
///     └──────────────────────────────────────────────┘
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private static let contentSize = NSSize(width: 1180, height: 760)
    private static let minimumSize = NSSize(width: 960, height: 620)
    private static let frameAutosaveName = "VeloraMain"
    private static let shellToolbarID = NSToolbar.Identifier("VeloraShell")

    private let model: SettingsModel
    private let selection = MainWindowSelection()
    private var paneObserver: AnyCancellable?
    /// Whether this window currently holds the regular-app activation. An
    /// `isVisible` check would double-acquire when show() reopens a
    /// MINIATURIZED window (isVisible is false there) and the hold would
    /// never drain.
    private var holdsActivation = false

    init(
        model: SettingsModel,
        supervisor: EngineSupervisor?,
        history: HistoryStore,
        meetings: MeetingStore,
        meetingCoordinator: MeetingCoordinator,
        meetingProcessor: MeetingProcessor,
        actions: MainWindowActions
    ) {
        self.model = model
        let root = MainRootView(
            model: model,
            selection: selection,
            supervisor: supervisor,
            history: history,
            meetings: meetings,
            meetingCoordinator: meetingCoordinator,
            meetingProcessor: meetingProcessor,
            actions: actions)

        let window = Self.makeShellWindow(
            rootView: LocalizedInterface { root }, title: AppIdentity.displayName, size: Self.contentSize, minimumSize: Self.minimumSize)
        // Reopens at the size and place the user left it: AppKit restores
        // the saved frame here and saves each move or resize. Not in
        // makeShellWindow, so selftest and harness windows never save one.
        window.setFrameAutosaveName(Self.frameAutosaveName)

        super.init(window: window)
        window.delegate = self

        // The log line makes "clicked a row, nothing happened" diagnosable.
        paneObserver = selection.$pane.sink { pane in
            veloraLog("Velora: main pane → \((pane ?? .modes).title)")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The chrome both shell windows share: full-size content so the glass
    /// sidebar starts at the very top with the traffic lights inside it, a
    /// transparent titlebar over the glass, and no visible title text
    /// (the window keeps its name for Mission Control and accessibility).
    /// The content's `WindowBackdrop` is the ground: its material shows what
    /// is behind the window only through a clear, non-opaque one.
    static func applyShellChrome(to window: NSWindow, title: String) {
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // A separator would paint a second "titlebar" band and make the
        // traffic lights look offset from the glass rail.
        window.titlebarSeparatorStyle = .none
        // An empty unified toolbar moves the traffic lights from (9, 9) to
        // (19, 19), inside the glass rail instead of on its rounded corner.
        window.toolbar = NSToolbar(identifier: shellToolbarID)
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.title = title
    }

    /// The host of a shell window's content, with no safe area: the content
    /// places itself under the title band. With one, macOS 26 stretches every
    /// `PaneScroll` up to the window's top edge, over the pane header, and
    /// the header's menus and buttons stop taking clicks.
    static func shellHosting<Root: View>(_ rootView: Root) -> NSHostingController<Root> {
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        return hosting
    }

    /// A shell window around SwiftUI content, centred at `size` and never
    /// smaller than `minimumSize`.
    static func makeShellWindow<Root: View>(
        rootView: Root, title: String, size: NSSize, minimumSize: NSSize
    ) -> NSWindow {
        // The window owns its size. By default the hosting controller grows
        // the window to the content's ideal width and pins the minimum to the
        // content's, and Home's grid reports the window's own width as both,
        // so every Home layout widened the window (1180 → 1432 pt) and it
        // could never shrink back. With sizing off the controller rewrites
        // contentMinSize from its view's constraints, so the minimum lives
        // there; the view spans the whole window (full-size content).
        let hosting = shellHosting(rootView)
        let window = ShellWindow(contentViewController: hosting)
        NSLayoutConstraint.activate([
            hosting.view.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumSize.width),
            hosting.view.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumSize.height),
        ])
        applyShellChrome(to: window, title: title)
        window.setContentSize(size)
        window.contentMinSize = minimumSize
        window.center()
        return window
    }

    /// Pure collection-behavior rule for `presentShell`, testable without WindowServer.
    static func shellCollectionBehavior(
        fromFullScreen: Bool,
        existing: NSWindow.CollectionBehavior
    ) -> NSWindow.CollectionBehavior {
        var behavior = existing
        if fromFullScreen {
            // Never drag the main window into a foreign full-screen Space:
            // let macOS switch to Desktop so the window and its NSMenu
            // dropdowns render cleanly.
            behavior.remove([.moveToActiveSpace, .canJoinAllSpaces, .fullScreenAuxiliary])
        } else {
            behavior.insert(.moveToActiveSpace)
        }
        return behavior
    }

    /// Shared show sequence for the main, Settings, and About windows.
    /// Accessory apps can swallow `makeKeyAndOrderFront` until the window is
    /// on screen — grey traffic lights on a front window were the symptom
    /// (see VisibleAlert). When invoked from a foreign full-screen Space,
    /// omit `.moveToActiveSpace` and `orderFrontRegardless()` so macOS moves
    /// to Desktop instead of floating the window over the full-screen app.
    static func presentShell(
        _ controller: NSWindowController,
        holding holds: inout Bool
    ) {
        guard let window = controller.window else {
            return
        }
        let fromFullScreen = AppActivation.isForeignFrontmostAppFullScreen()
        if !holds {
            holds = true
            AppActivation.acquireRegular(for: window)
        } else {
            AppActivation.ensureRegular()
        }
        window.collectionBehavior = shellCollectionBehavior(
            fromFullScreen: fromFullScreen, existing: window.collectionBehavior)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        controller.showWindow(nil)
        if !fromFullScreen {
            window.orderFrontRegardless()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Shows the window, activating the app so it becomes key. Optionally
    /// selects a pane (e.g. the HUD's "Open Velora" → Modes, or ⌘, → Settings).
    /// While the window is open the app runs as a regular app so the menu bar
    /// carries the Velora menus (user report: no app menu when focused).
    func show(selecting pane: MainPane? = nil, settingsSection: SettingsSection? = nil) {
        if pane == .settings {
            selection.requestSettings(settingsSection)
        } else if let pane {
            selection.request(pane)
        } else if let settingsSection {
            selection.requestSettings(settingsSection)
        }
        Self.presentShell(self, holding: &holdsActivation)
    }

    /// Persists debounced free-text Settings edits immediately (app termination).
    func flushPendingEdits() {
        model.flushMeetingNotesPrompt()
    }

    /// The mode with unsaved edits, open or parked when the pane closed.
    /// An update relaunch waits on it (AppDelegate's `restartBlock`).
    var unsavedModeName: String? {
        ModesViewModel.unsavedModeName(open: selection.openModes)
    }

    /// Asked before Velora quits. Unsaved mode edits, open or parked when
    /// the pane closed, get Save / Don't Save / Cancel; false keeps Velora
    /// running (Cancel, a save that failed, or a quit while the prompt is
    /// already up).
    func confirmQuit() -> Bool {
        ModesViewModel.confirmQuit(
            open: selection.openModes,
            ask: { Self.askBeforeQuit(saving: $0) },
            report: { Self.reportQuitFailure($0) })
    }

    private static func askBeforeQuit(saving name: String) -> ModesViewModel.QuitAnswer {
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(name)” before quitting?"
        alert.informativeText = "Your edits to this mode aren't saved yet."
        alert.addButton(withTitle: L10n.text("Save"))
        alert.addButton(withTitle: L10n.text("Don't Save"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        switch runQuitAlert(alert) {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .dontSave
        default:
            return .cancel
        }
    }

    private static func reportQuitFailure(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = "Can't save mode"
        alert.informativeText = reason
        _ = runQuitAlert(alert)
    }

    /// Shows a quit alert where the user can reach it, as VisibleAlert
    /// does: a regular app while it's up (with the window closed, Velora
    /// is an accessory with no Dock icon), a modal-panel level, and no
    /// hiding on deactivate. Modal, not VisibleAlert's async sessions:
    /// `applicationShouldTerminate` needs the answer before it returns.
    /// The main window has been on screen, so the app has the WindowServer
    /// connection `runModal` needs (see VisibleAlert).
    private static func runQuitAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        AppActivation.acquireRegular()
        defer { AppActivation.releaseRegular() }

        alert.layout()
        let window = alert.window
        window.level = .modalPanel
        window.hidesOnDeactivate = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    func windowWillClose(_ notification: Notification) {
        model.flushMeetingNotesPrompt()
        if holdsActivation {
            holdsActivation = false
            AppActivation.releaseRegular(for: window)
        }
    }
}

// MARK: - SwiftUI shell

/// Internal (not private) so `--snapshot` can render the same shell offscreen.
struct MainRootView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @ObservedObject var selection: MainWindowSelection
    let supervisor: EngineSupervisor?
    let history: HistoryStore
    let meetings: MeetingStore
    let meetingCoordinator: MeetingCoordinator
    let meetingProcessor: MeetingProcessor
    let actions: MainWindowActions

    var body: some View {
        WindowShell {
            MainSidebar(selection: selection, supervisor: supervisor, model: model)
        } detail: {
            detail(for: selection.current)
        }
    }

    @ViewBuilder
    private func detail(for pane: MainPane) -> some View {
        switch pane {
        case .modes:
            // Draws its own PaneHeader (New Mode, or Save on a mode) and
            // swaps list and editor in place.
            ModesSettingsView(supervisor: supervisor, selection: selection)
        case .history:
            HistoryPane(model: model, selection: selection, history: history, supervisor: supervisor)
        case .stats:
            // Draws its own PaneHeader: the range and Share live inside it.
            StatsPane(model: model, selection: selection, history: history)
        case .dictionary:
            // Draws its own PaneHeader: the search and Add state live inside it.
            DictionarySettingsView(model: model)
        case .meetings:
            // Draws its own PaneHeader (search, Start Meeting Notes…, ⚙) and
            // swaps list and detail in place.
            MeetingsSettingsView(
                model: model, coordinator: meetingCoordinator,
                processor: meetingProcessor, store: meetings)
        case .settings:
            SettingsPane(
                model: model, selection: selection,
                openSetupAssistant: actions.openSetupAssistant)
        }
    }
}

/// Settings inside the one Velora window: the pane title over the one-page
/// `SettingsPage`.
struct SettingsPane: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @ObservedObject var selection: MainWindowSelection
    let openSetupAssistant: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WindowShellMetrics.headerGap) {
            PaneHeader(title: MainPane.settings.title)
            SettingsPage(
                model: model, scrollTarget: $selection.settingsSection,
                openSetupAssistant: openSetupAssistant)
        }
    }
}

/// History: the pane title with the search box and app filter beside it,
/// a one-line stats strip, then the journal. One view model, owned here,
/// feeds the header and the journal; the strip opens the Stats pane.
struct HistoryPane: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    let selection: MainWindowSelection
    @StateObject private var viewModel: HistoryViewModel
    @StateObject private var stats: StatsViewModel

    init(
        model: SettingsModel, selection: MainWindowSelection, history: HistoryStore,
        supervisor: EngineSupervisor?
    ) {
        self.model = model
        self.selection = selection
        _viewModel = StateObject(wrappedValue: HistoryViewModel(history: history, supervisor: supervisor))
        _stats = StateObject(wrappedValue: StatsViewModel(history: history))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.section) {
            PaneHeader(title: MainPane.history.title) {
                HistoryHeaderControls(viewModel: viewModel)
            }
            StatsStrip(viewModel: stats) { selection.request(.stats) }
            HistorySettingsView(model: model, viewModel: viewModel)
        }
        .onAppear { stats.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .veloraHistoryChanged)) { _ in
            stats.reload()
        }
    }
}

/// The main window's glass sidebar: the five content panes, a divided
/// Settings row with the ⌘, hint, and at the bottom the engine status and
/// the updater.
struct MainSidebar: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var selection: MainWindowSelection
    let supervisor: EngineSupervisor?
    let model: SettingsModel
    @FocusState private var listFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.sidebarFocusOverride) private var focusOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The one selection pill, which glides between rows.
    @Namespace private var pillSpace

    /// The pill glides only in the key window, where a click, ⌘1–⌘5 or an
    /// arrow key moved it; a window in the background (and every harness
    /// window, which is never key) shows the new selection at once.
    private var selectionAnimation: Animation? {
        controlActiveState == .key ? VeloraMotion.unlessReduced(VeloraMotion.glide, reduceMotion) : nil
    }

    var body: some View {
        let focus = focusOverride
            ?? SidebarFocus(listFocused: listFocused, window: controlActiveState)
        FloatingSidebar {
            SidebarTopSpace()
            // Focusable as one list, like Finder's sidebar: Tab lands on it
            // and ↑/↓ walk every pane including Settings through `request`,
            // so Modes can still hold a switch while it has unsaved edits.
            VStack(alignment: .leading, spacing: WindowShellMetrics.rowSpacing) {
                ForEach(MainPane.contentPanes) { pane in
                    Button {
                        selection.request(pane)
                    } label: {
                        SidebarRow(
                            symbol: pane.symbol, title: pane.title,
                            selected: selection.current == pane,
                            focus: focus, tint: pane.tint, pillSpace: pillSpace
                        ) {
                            Kbd(pane.shortcutHint, style: .ghost)
                        }
                    }
                    .buttonStyle(.pressable)
                }
                Spacer(minLength: VeloraSpacing.m)
                Button {
                    selection.request(.settings)
                } label: {
                    SidebarRow(
                        symbol: MainPane.settings.symbol,
                        title: MainPane.settings.title,
                        selected: selection.current == .settings,
                        focus: focus, tint: MainPane.settings.tint, pillSpace: pillSpace
                    ) {
                        Kbd(MainPane.settings.shortcutHint, style: .ghost)
                    }
                }
                .buttonStyle(.pressable)
            }
            .animation(selectionAnimation, value: selection.current)
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                selection.request(selection.current.moved(direction))
            }
            VStack(alignment: .leading, spacing: 8) {
                EngineStatusLine(supervisor: supervisor)
                SidebarUpdateRow(model: model)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }
}

/// What the sidebar's updater line says, from the one source Settings also
/// reads (`SettingsModel`'s installer and checker mirrors).
enum SidebarUpdate: Equatable {
    case upToDate
    case checking
    case available(version: String)
    case downloading(percent: Int)
    case verifying
    case ready(version: String)
    case installing
    case failed(String)

    /// `SettingsModel.checkForUpdatesNow` sets this while a check runs.
    static let checkingStatus = "Checking…"

    /// An installer step outranks a found release, which outranks the last
    /// check's caption.
    static func make(
        installer: UpdateInstaller.State, available: UpdateChecker.Update?, checkStatus: String?
    ) -> SidebarUpdate {
        switch installer {
        case .downloading(_, let progress):
            return .downloading(percent: min(99, max(0, Int((progress * 100).rounded()))))
        case .verifying:
            return .verifying
        case .ready(let version):
            return .ready(version: version)
        case .installing:
            return .installing
        case .idle, .failed:
            break
        }

        if let available {
            return .available(version: available.version)
        }

        guard let checkStatus else {
            return .upToDate
        }
        if checkStatus == checkingStatus {
            return .checking
        }
        let upToDate = SettingsModel.statusAfterSuccessfulUpdateCheck(
            availableUpdate: nil, currentVersion: VeloraAppInfo.shortVersion)
        return checkStatus == upToDate ? .upToDate : .failed(checkStatus)
    }

    /// The line in plain words.
    var title: String {
        switch self {
        case .upToDate: return "Up to date"
        case .checking: return "Checking…"
        case .available: return "Update available — Install"
        case .downloading(let percent): return "Downloading update \(percent)%"
        case .verifying: return "Verifying update…"
        case .ready: return "Restart to update"
        case .installing: return "Installing…"
        case .failed: return "Couldn't check"
        }
    }
}

/// "Up to date · Check now" under the engine line. The state is
/// `SidebarUpdate.make` over the settings model; the actions are the
/// model's too, so Settings and the sidebar never disagree.
struct SidebarUpdateRow: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel

    private var state: SidebarUpdate {
        SidebarUpdate.make(
            installer: model.updateState, available: model.availableUpdate,
            checkStatus: model.updateCheckStatus)
    }

    var body: some View {
        let state = state
        HStack(spacing: VeloraSpacing.s) {
            switch state {
            case .available:
                linkButton(state.title, action: model.showUpdateWindow)
            case .ready:
                linkButton(state.title, action: model.installStagedUpdate)
            case .upToDate:
                caption(state.title)
                Spacer(minLength: VeloraSpacing.xs)
                quietButton("Check", label: "Check now", action: model.checkForUpdatesNow)
            case .failed(let reason):
                caption(state.title)
                Spacer(minLength: VeloraSpacing.xs)
                quietButton("Try again", label: "Try again", action: model.checkForUpdatesNow)
                    .help(reason)
            case .checking, .downloading, .verifying, .installing:
                ProgressView().controlSize(.mini)
                caption(state.title)
            }
        }
        .frame(minHeight: 16)
    }

    private func caption(_ text: String) -> some View {
        Text(L10n.text(text))
            .font(.system(size: 11.5))
            .foregroundStyle(VeloraPanel.ink2)
            .lineLimit(1)
    }

    /// A quiet action on the row's trailing edge: ink2 text, no web-blue.
    private func quietButton(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L10n.text(title))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeloraPanel.ink2)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(label))
    }

    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L10n.text(title))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeloraBrand.link)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
    }
}

/// "● Ready · 0.44.0" — a 6 pt dot and an 11 pt caption. Green once the
/// supervisor's ready handshake landed; amber "Starting…", "Downloading
/// 42%", "Loading models…", "Updating engine…" or "Problem" otherwise. A
/// problem puts what went wrong, which names the fix, on the lines below.
/// `EngineStatusModel` keeps it current.
///
///     ● Ready · 0.44.0
///     ● Problem
///       uv not found. Install it
///       from https://astral.sh/uv
struct EngineStatusLine: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @StateObject private var status: EngineStatusModel

    init(supervisor: EngineSupervisor?) {
        _status = StateObject(wrappedValue: EngineStatusModel(supervisor: supervisor))
    }

    /// How long "Starting…" shows before the line calls the start stuck.
    /// The supervisor keeps no launch deadline, and the slow startup work
    /// (first-run setup, an update's dependency sync, model downloads, the
    /// speech-model load) reports a loading status, so a minute with no
    /// report is a stall.
    static let startupWait: TimeInterval = 60
    private static let dotDiameter: CGFloat = 6
    private static let captionSize: CGFloat = 11.5
    /// The dot's centre above the caption's first baseline: the middle of
    /// the font's line box, where centring put it beside one line.
    private static let dotLift: CGFloat = {
        let font = NSFont.systemFont(ofSize: captionSize)
        return (font.ascender + font.descender) / 2
    }()

    /// The caption is "Ready · 0.44.0" once ready: the state reads on the
    /// left and the version sits right-aligned in muted ink.
    private var captionParts: (state: String, version: String?) {
        let parts = status.caption.components(separatedBy: " · ")
        guard parts.count == 2 else { return (status.caption, nil) }
        return (parts[0], parts[1])
    }

    private var stateText: String { captionParts.state }
    private var version: String? { captionParts.version }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
            Circle()
                .fill(status.state == .ready ? VeloraStatus.success : VeloraStatus.warning)
                .frame(width: Self.dotDiameter, height: Self.dotDiameter)
                // A soft halo of the dot's own colour, so the status reads
                // as a lamp rather than a full stop.
                .shadow(
                    color: (status.state == .ready ? VeloraStatus.success : VeloraStatus.warning).opacity(0.55),
                    radius: 2.5)
                .animation(VeloraMotion.standard, value: status.state == .ready)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.dotLift }
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(stateText))
                    .font(.system(size: Self.captionSize))
                    .foregroundStyle(VeloraPanel.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = status.detail {
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(VeloraPanel.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let version {
                Spacer(minLength: VeloraSpacing.xs)
                Text(version)
                    .font(.system(size: Self.captionSize))
                    .foregroundStyle(VeloraPanel.ink3)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .onAppear { status.refresh() }
        .accessibilityElement(children: .combine)
    }

    /// The state in plain words, the version once ready: "Ready · 0.44.0",
    /// "Downloading 42%" while a model downloads, "Loading models…" for other
    /// startup work, "Updating engine…" for an update's dependency sync. A
    /// failure the supervisor reports, or a start with no report for
    /// `startupWait`, reads "Problem" (`detail` says what and how to fix it).
    static func caption(
        state: EngineSupervisor.State, loading: String?, waited: TimeInterval, version: String
    ) -> String {
        if state == .ready {
            return "Ready · \(version)"
        }

        if case .degraded = state {
            return "Problem"
        }

        if let loading {
            if loading == EngineSupervisor.updatingStatus {
                return "Updating engine…"
            }
            if let percent = downloadPercent(loading) {
                return "Downloading \(percent)%"
            }
            return "Loading models…"
        }

        return waited < startupWait ? "Starting…" : "Problem"
    }

    /// What went wrong, when the line reads "Problem".
    static func detail(
        state: EngineSupervisor.State, loading: String?, waited: TimeInterval
    ) -> String? {
        if case .degraded(let reason) = state {
            return reason
        }

        guard state != .ready, loading == nil, waited >= startupWait else {
            return nil
        }
        return "Engine hasn't started. Quit and reopen Velora."
    }

    /// 42 from "Downloading the speech model (1.6 GB): 42%".
    static func downloadPercent(_ loading: String) -> Int? {
        guard loading.hasPrefix("Download"), loading.hasSuffix("%"),
              let digits = loading.dropLast().split(separator: " ").last
                .map({ $0.drop(while: { !$0.isNumber }) }),
              let percent = Int(digits)
        else { return nil }
        return min(max(percent, 0), 100)
    }
}

/// What the sidebar's engine line says, kept current by the supervisor's
/// notifications rather than a poll: a state change, a loading change, a
/// status reply. The one timer fires when a quiet start reaches
/// `startupWait`, to say it is stuck.
///
///     launching ──(quiet 60 s)──▶ timer ──▶ "Engine hasn't started…"
///     any report ──▶ refresh, timer rescheduled from `quietSince`
final class EngineStatusModel: ObservableObject {
    @Published private(set) var state = EngineSupervisor.State.stopped
    @Published private(set) var caption = ""
    /// What went wrong, under a "Problem" caption.
    @Published private(set) var detail: String?

    private let supervisor: EngineSupervisor?
    private let version: String
    private var observers: [NSObjectProtocol] = []
    private var stallTimer: Timer?

    init(supervisor: EngineSupervisor?, version: String? = nil) {
        self.supervisor = supervisor
        self.version = version ?? VeloraAppInfo.shortVersion
        let names: [Notification.Name] = [
            .veloraEngineStateChanged, .veloraEngineLoading,
            .veloraEngineStatus, .veloraEngineSetupChanged,
        ]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.refresh()
            })
        }
        refresh()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        stallTimer?.invalidate()
    }

    /// Re-reads the supervisor. `now` is a test seam for the stall clock.
    func refresh(now: Date = Date()) {
        state = supervisor?.state ?? .stopped
        let loading = supervisor?.loadingStatus
        let quietSince = supervisor?.quietSince
        let waited = quietSince.map { now.timeIntervalSince($0) } ?? 0
        caption = EngineStatusLine.caption(
            state: state, loading: loading, waited: waited, version: version)
        detail = EngineStatusLine.detail(state: state, loading: loading, waited: waited)

        // Only a quiet start can turn into a stall; anything else waits for
        // the supervisor's next report. Without a supervisor (the snapshot
        // harnesses) there is no clock to run.
        stallTimer?.invalidate()
        stallTimer = nil
        var starting = state != .ready && loading == nil
        if case .degraded = state {
            starting = false
        }
        guard starting, let quietSince, waited < EngineStatusLine.startupWait else {
            return
        }

        let timer = Timer(
            fire: quietSince.addingTimeInterval(EngineStatusLine.startupWait),
            interval: 0, repeats: false
        ) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        stallTimer = timer
    }
}
