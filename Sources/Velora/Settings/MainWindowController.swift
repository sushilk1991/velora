import AppKit
import Combine
import SwiftUI

/// The panes of the one "Velora" window, in sidebar order. Settings sits last,
/// separated by a divider from the content panes, and owns its own horizontal
/// section strip (`SettingsTab`).
enum MainPane: String, CaseIterable, Identifiable {
    case home, history, stats, meetings, dictionary, modes, settings

    /// The six content panes reachable via View › ⌘1–⌘6. Settings is reached
    /// via ⌘, in the App menu (and ↑/↓ or click in the sidebar).
    static let contentPanes: [MainPane] = [
        .home, .history, .stats, .meetings, .dictionary, .modes,
    ]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return L10n.text("Home")
        case .history: return L10n.text("History")
        case .stats: return L10n.text("Stats")
        case .meetings: return L10n.text("Meetings")
        case .dictionary: return L10n.text("Dictionary")
        case .modes: return L10n.text("Modes")
        case .settings: return L10n.text("Settings")
        }
    }

    /// Monochrome, non-filled sidebar symbols (Finder/Notes idiom).
    var symbol: String {
        switch self {
        case .home: return "house"
        case .history: return "clock.arrow.circlepath"
        case .stats: return "chart.bar"
        case .meetings: return "person.2.wave.2"
        case .dictionary: return "character.book.closed"
        case .modes: return "slider.horizontal.3"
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
/// stability; `current` resolves nil to Home.
final class MainWindowSelection: ObservableObject {
    @Published var pane: MainPane? = .home
    @Published var settingsTab: SettingsTab? = .general

    /// The Modes pane's model while it shows. It can hold a switch while
    /// a mode has unsaved edits, and switches once the user answers.
    weak var openModes: ModesViewModel?

    var current: MainPane { pane ?? .home }
    var currentSettingsTab: SettingsTab { settingsTab ?? .general }

    /// Every switch: a sidebar click, ⌘1–⌘6, ⌘,, Open Velora and deep links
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

    /// Switches to the Settings pane and optionally selects an inner section
    /// tab. Leaving Modes with unsaved edits goes through the same leave guard.
    func requestSettings(_ tab: SettingsTab? = nil) {
        if current == .settings {
            if let tab { settingsTab = tab }
            return
        }
        if let openModes, !openModes.requestLeave({ [weak self] in
            if let tab { self?.settingsTab = tab }
            self?.pane = .settings
        }) {
            return
        }
        if let tab { settingsTab = tab }
        pane = .settings
    }
}

/// App actions the main window triggers but does not own. Injected by the
/// AppDelegate so the window never reaches for a global.
struct MainWindowActions {
    /// Home's Start/Stop Dictation: the menubar's toggle, except that a take
    /// it starts only copies (`DictationController.toggleFromHome`).
    var toggleDictation: () -> Void
    /// The same action as the menubar "Start Meeting Notes…".
    var startMeeting: () -> Void
    /// Selects the Settings pane (optionally deep-linking to a section tab).
    var openSettings: (SettingsTab?) -> Void = { _ in }
    /// Opens the focused notes window for one meeting.
    var openMeetingNotes: (String) -> Void
    /// Opens Settings › Advanced, where the meeting preferences live.
    var openMeetingSettings: () -> Void = {}
    /// Opens the first-run setup assistant (Settings › Advanced › Tools).
    var openSetupAssistant: () -> Void = {}
    /// The dictation phase behind `toggleDictation`, for Home's button.
    var dictation = DictationActivity()
}

/// The dictation phase as the main window sees it. The AppDelegate mirrors
/// the controller's phase in here, as it does for the menubar icon, so
/// Home's Start Dictation reads Stop while listening.
final class DictationActivity: ObservableObject {
    @Published var phase: DictationController.Phase = .idle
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

/// The main window: a floating glass sidebar (Home, History, Stats, Meetings,
/// Dictionary, Modes, then Settings and the engine status) beside one pane.
///
///     ┌──────────────────────────────────────────────┐
///     │ ●●●                                          │  traffic lights in the glass
///     │ ┌────────┐  Home              [mic] [Start]  │
///     │ │ ▒rows▒ │                                   │
///     │ │        │  pane content                     │
///     │ │ ⚙ ⌘,   │                                   │
///     │ │ ● ready│                                   │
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
    private var tabObserver: AnyCancellable?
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
            veloraLog("Velora: main pane → \((pane ?? .home).title)")
        }
        tabObserver = selection.$settingsTab.sink { tab in
            veloraLog("Velora: settings pane → \((tab ?? .general).title)")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The chrome both shell windows share: full-size content so the glass
    /// sidebar starts at the very top with the traffic lights inside it, a
    /// transparent titlebar on the canvas colour, and no visible title text
    /// (the window keeps its name for Mission Control and accessibility).
    static func applyShellChrome(to window: NSWindow, title: String) {
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // A separator would paint a second "titlebar" band and make the
        // traffic lights look offset from the glass rail.
        window.titlebarSeparatorStyle = .none
        // An empty unified toolbar moves the traffic lights from (9, 9) to
        // (19, 19): 11 pt inside the glass rail instead of 1 pt from its
        // rounded corner, and level with the pane title (WindowShellMetrics).
        window.toolbar = NSToolbar(identifier: shellToolbarID)
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.backgroundColor = VeloraPanel.canvasColor
        window.title = title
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
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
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
    /// selects a pane (e.g. the HUD's "Open Velora" → Home, or ⌘, → Settings).
    /// While the window is open the app runs as a regular app so the menu bar
    /// carries the Velora menus (user report: no app menu when focused).
    func show(selecting pane: MainPane? = nil, settingsTab: SettingsTab? = nil) {
        if pane == .settings {
            selection.requestSettings(settingsTab)
        } else if let pane {
            selection.request(pane)
        } else if let settingsTab {
            selection.requestSettings(settingsTab)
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
        WindowShell(detailEdges: .padded) {
            MainSidebar(selection: selection, supervisor: supervisor)
        } detail: {
            detail(for: selection.current)
        }
    }

    @ViewBuilder
    private func detail(for pane: MainPane) -> some View {
        switch pane {
        case .home:
            HomeView(
                model: model, selection: selection, history: history,
                meetings: meetings, actions: actions)
        case .history:
            HistoryPane(model: model, history: history, supervisor: supervisor,
                        onEditStyle: { selection.request(.modes) })
        case .stats:
            StatsPane(model: model, history: history)
        case .meetings:
            // Draws its own PaneHeader (search, Start Meeting Notes…) and
            // swaps list and detail in place.
            MeetingsSettingsView(
                model: model, coordinator: meetingCoordinator,
                processor: meetingProcessor, store: meetings,
                openMeetingSettings: actions.openMeetingSettings)
        case .dictionary:
            // Draws its own PaneHeader: the search and Add state live inside it.
            DictionarySettingsView(model: model)
        case .modes:
            // Draws its own PaneHeader (New Mode, or Save on a mode) and
            // swaps list and editor in place.
            ModesSettingsView(supervisor: supervisor, selection: selection)
        case .settings:
            SettingsPane(
                model: model, selection: selection,
                meetingCoordinator: meetingCoordinator,
                openSetupAssistant: actions.openSetupAssistant)
        }
    }
}

/// Settings inside the one Velora window: `PaneHeader` carries the snug
/// segmented section picker in its trailing slot (matching Home and History),
/// over a full-width responsive canvas with zero dead right-hand void.
struct SettingsPane: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @ObservedObject var selection: MainWindowSelection
    let meetingCoordinator: MeetingCoordinator
    let openSetupAssistant: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.l) {
            PaneHeader(title: MainPane.settings.title) {
                SettingsSectionStrip(selection: selection)
            }
            detail(for: selection.currentSettingsTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func detail(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsView(model: model)
        case .dictation:
            DictationSettingsView(model: model)
        case .shortcuts:
            ShortcutsSettingsView(model: model)
        case .models:
            ModelSettingsView(model: model)
        case .advanced:
            AdvancedSettingsView(
                model: model, coordinator: meetingCoordinator,
                openSetupAssistant: openSetupAssistant)
        }
    }
}

/// Concentric glass capsule section picker for the Settings header
/// (`General` … `Advanced`). Every segment — first, middle, and last — shares
/// the same concentric inner radius (`VeloraRadius.capsule - 2 = 12 pt`) so
/// switching tabs never flashes mismatched square/rounded corners.
struct SettingsSectionStrip: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var selection: MainWindowSelection
    @State private var hovered: SettingsTab?

    private static let trackHeight: CGFloat = 30
    private static let trackPadding: CGFloat = 2
    private static let outerRadius: CGFloat = VeloraRadius.capsule
    private static let innerRadius: CGFloat = VeloraRadius.capsule - 2

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SettingsTab.allCases) { tab in
                let selected = selection.currentSettingsTab == tab
                Button {
                    withAnimation(VeloraMotion.quick) {
                        selection.settingsTab = tab
                    }
                } label: {
                    Text(tab.title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(height: Self.trackHeight - Self.trackPadding * 2)
                        .background(
                            RoundedRectangle(cornerRadius: Self.innerRadius, style: .circular)
                                .fill(pillFill(selected: selected, hovered: hovered == tab))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Self.innerRadius, style: .circular))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hovered = tab
                    } else if hovered == tab {
                        hovered = nil
                    }
                }
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(Self.trackPadding)
        .frame(height: Self.trackHeight)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: Self.outerRadius, style: .circular)
                .fill(VeloraPanel.groupFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.outerRadius, style: .circular)
                .strokeBorder(VeloraPanel.hairline, lineWidth: 1)
        )
        .onMoveCommand { direction in
            let tabs = SettingsTab.allCases
            guard let index = tabs.firstIndex(of: selection.currentSettingsTab) else { return }
            switch direction {
            case .left:
                selection.settingsTab = tabs[max(index - 1, 0)]
            case .right:
                selection.settingsTab = tabs[min(index + 1, tabs.count - 1)]
            default:
                break
            }
        }
    }

    private func pillFill(selected: Bool, hovered: Bool) -> Color {
        if selected {
            return VeloraPanel.sidebarSelection
        }
        return hovered ? Color.primary.opacity(0.05) : .clear
    }
}

/// History: the pane title with the search box and app filter beside it,
/// over the journal. One view model, owned here, feeds both.
struct HistoryPane: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    var onEditStyle: () -> Void
    @StateObject private var viewModel: HistoryViewModel

    init(model: SettingsModel, history: HistoryStore, supervisor: EngineSupervisor?,
         onEditStyle: @escaping () -> Void = {}) {
        self.model = model
        self.onEditStyle = onEditStyle
        _viewModel = StateObject(wrappedValue: HistoryViewModel(history: history, supervisor: supervisor))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            PaneHeader(title: MainPane.history.title) {
                HistoryHeaderControls(viewModel: viewModel)
            }
            HistorySettingsView(model: model, viewModel: viewModel, onEditStyle: onEditStyle)
        }
    }
}

/// Stats: the pane title with the range picker and Share beside it, over
/// the dashboard. Same one-view-model arrangement as `HistoryPane`.
struct StatsPane: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @StateObject private var viewModel: IntelligenceViewModel

    init(model: SettingsModel, history: HistoryStore) {
        self.model = model
        _viewModel = StateObject(wrappedValue: IntelligenceViewModel(history: history))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.m) {
            PaneHeader(title: MainPane.stats.title) {
                StatsHeaderControls(viewModel: viewModel)
            }
            IntelligenceSettingsView(model: model, viewModel: viewModel)
        }
    }
}

/// The main window's glass sidebar: content pane rows, a divided Settings row
/// with the ⌘, hint, and the engine status line at the bottom.
struct MainSidebar: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var selection: MainWindowSelection
    let supervisor: EngineSupervisor?
    @FocusState private var listFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        let focus = SidebarFocus(listFocused: listFocused, window: controlActiveState)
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
                            focus: focus)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: VeloraSpacing.m)
                Divider()
                    .opacity(0.45)
                    .padding(.horizontal, VeloraSpacing.s)
                    .padding(.bottom, VeloraSpacing.xs)
                Button {
                    selection.request(.settings)
                } label: {
                    SidebarRow(
                        symbol: MainPane.settings.symbol,
                        title: MainPane.settings.title,
                        selected: selection.current == .settings,
                        focus: focus
                    ) {
                        Text(L10n.text("⌘,"))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                selection.request(selection.current.moved(direction))
            }
            EngineStatusLine(supervisor: supervisor)
                .padding(.horizontal, VeloraSpacing.s)
                .padding(.vertical, VeloraSpacing.s)
        }
    }
}

/// "● Ready · 0.23.0" — a 6 pt dot and an 11 pt caption. Green once the
/// supervisor's ready handshake landed; amber "Starting…", "Loading
/// models…", "Updating the speech engine…" or what went wrong otherwise.
/// `EngineStatusModel` keeps it current. A failure wraps rather than
/// losing its fix to truncation, with the dot on its first line:
///
///     ● Ready · 0.25.0
///     ● uv not found. Install it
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
    private static let captionSize: CGFloat = 11
    /// The dot's centre above the caption's first baseline: the middle of
    /// the font's line box, where centring put it beside one line.
    private static let dotLift: CGFloat = {
        let font = NSFont.systemFont(ofSize: captionSize)
        return (font.ascender + font.descender) / 2
    }()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
            Circle()
                .fill(status.state == .ready ? VeloraStatus.success : VeloraStatus.warning)
                .frame(width: Self.dotDiameter, height: Self.dotDiameter)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.dotLift }
            Text(L10n.text(status.caption))
                .font(.system(size: Self.captionSize))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { status.refresh() }
        .accessibilityElement(children: .combine)
    }

    /// The state in plain words, the version once ready. "Loading models…"
    /// while startup reports progress, so a long download does not read as
    /// a stuck start; an update's dependency sync reads as itself. A failure
    /// the supervisor reports reads in its own words, which name the fix
    /// ("uv not found. Install it from …"); a start with no report for
    /// `startupWait` says so and what to do.
    static func caption(
        state: EngineSupervisor.State, loading: String?, waited: TimeInterval, version: String
    ) -> String {
        if state == .ready {
            return "Ready · \(version)"
        }

        if case .degraded(let reason) = state {
            return reason
        }

        if let loading {
            return loading == EngineSupervisor.updatingStatus ? loading : "Loading models…"
        }

        return waited < startupWait ? "Starting…" : "Engine hasn't started. Quit and reopen Velora."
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

    private let supervisor: EngineSupervisor?
    private let version: String
    private var observers: [NSObjectProtocol] = []
    private var stallTimer: Timer?

    init(supervisor: EngineSupervisor?, version: String = VeloraAppInfo.shortVersion) {
        self.supervisor = supervisor
        self.version = version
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
