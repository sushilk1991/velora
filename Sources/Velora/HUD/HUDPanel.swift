import AppKit
import SwiftUI

extension Notification.Name {
    /// HUD placement / always-visible preference changed (Settings picker or
    /// the HUD's own context menu). AppDelegate re-applies panel preferences;
    /// SettingsModel re-reads the config so an open Settings window stays live.
    static let veloraHUDPrefsChanged = Notification.Name("VeloraHUDPrefsChanged")
}

/// Owns the HUD's NSPanel and drives state transitions on the model.
///
/// Panel configuration follows the design brief §1.2 / spike findings:
/// borderless non-activating panel at `.floating` level (as 0.25.0 shipped;
/// under the Dock, the menu bar and alerts) that joins all Spaces and never
/// takes focus. The capsule itself is interactive: click
/// toggles dictation, right-click opens quick actions, drag repositions;
/// the transparent panel margins stay click-through.
final class HUDPanel: NSObject {
    /// Widest capsule plus room for the shadow and entrance offset, and for
    /// the mode strip above (or below) the tallest card: 124 pt card, 36 pt
    /// strip and its gap, and the strip's shadow.
    static let panelSize = NSSize(width: 500, height: 240)

    /// Everything the HUD's click/menu surface needs from the app. Wired by
    /// AppDelegate once the modules exist.
    struct MenuHooks {
        var isRecording: () -> Bool
        var isMeetingRecording: () -> Bool
        var recents: () -> [DictationRecord]
        var toggleDictation: () -> Void
        var stopMeeting: () -> Void
        /// Opens the main window on Home.
        var openMain: () -> Void
        var fixRecent: ((DictationRecord) -> Void)? = nil
    }

    let model = HUDModel()

    /// Left-click on the capsule (start/stop dictation). Wired by AppDelegate.
    var onTap: (() -> Void)?
    /// Called whenever the shared surface returns to hidden/standby. This lets
    /// deferred feedback owned by another controller resume without coupling
    /// every file/meeting toast back to DictationController.
    var onAvailable: (() -> Void)?
    var menuHooks: MenuHooks?

    private let panel: NSPanel
    private let visibility: () -> Bool
    private var pillEnabled: Bool {
        visibility()
    }
    /// Whether the question on the pill still waits for Return or Esc.
    var isAsking: () -> Bool = { false }
    /// Selftest hook: whether the panel is ordered on screen right now.
    var isOnScreen: Bool { panel.isVisible }
    /// Selftest hook: the panel's window level.
    var level: NSWindow.Level { panel.level }
    /// Selftest hook: the pill's AppKit tooltip right now.
    var toolTip: String? { panel.contentView?.toolTip }
    /// Selftest hook: the panel's hosting view for hit-test and context-menu checks.
    var contentViewForTesting: NSView? { panel.contentView }
    /// DESIGN.md §6 HUD copy: ≤ 4 words a phrase, joined by a full stop.
    private static let standbyToolTip = "Click to dictate. Right-click for more."
    private var hideWorkItem: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    /// Cursor tracking for `ignoresMouseEvents` (see init): event monitors for
    /// low latency plus a slow timer safety net, running only while visible.
    private var mouseMonitors: [Any] = []
    private var mouseSyncTimer: Timer?
    /// AppKit tracks menus in a nested run-loop mode. The HUD's local
    /// mouse-move monitor and `.common` timer otherwise keep doing hit tests
    /// in that same loop while the user moves through a menu, competing with
    /// native highlight tracking. Nested submenus can send their own begin/end
    /// notifications, so use a depth rather than a Boolean.
    private(set) var menuTrackingDepth = 0
    private var menuTrackingObservers: [NSObjectProtocol] = []
    /// Set when a placement/visibility preference changes while a session is
    /// on screen — moving the capsule mid-recording would yank it out from
    /// under the user's eyes. Applied when the HUD settles back to idle.
    private var needsPrefsReapply = false
    /// Caches the interactive hit rect so the hot mouse path is a single
    /// `rect.contains`. Without it, a global mouse monitor that fires for EVERY
    /// system-wide move (the pill is always on screen) re-ran Core Text width
    /// measurement through `capsuleMetrics` on each move during a session. The
    /// cache keys on the whole tuple the rect derives from — panel frame, state,
    /// edge, session context — so any change (including a window-server frame
    /// relocation on display reconfiguration, which we do not drive) recomputes
    /// on the next move. Keying on the full tuple means there is no separate
    /// invalidation step to forget.
    private let hitRectCache = HUDHitRectCache()
    /// The mode strip's rect, memoized the same way: measuring every mode name
    /// on each mouse move would put Core Text on the hot path.
    private let stripRectCache = HUDHitRectCache()

    /// False for a selftest that needs the pill "open" (so keys and strips
    /// run their real paths) without a window ever reaching the screen.
    private let ordersWindow: Bool

    init(
        pillEnabled: @escaping () -> Bool = { AppConfig.shared.hudVisible },
        ordersWindow: Bool = true
    ) {
        self.ordersWindow = ordersWindow
        visibility = pillEnabled
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The HUD must remain a dark, high-contrast control surface even when
        // Velora or the app behind it uses a light appearance. Pinning the host
        // appearance also keeps macOS 26 glass and native controls dark.
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = false  // the capsule draws its own animated shadow
        // Click-through by default: the panel is far larger than the capsule
        // (animation headroom), and the window server routes every click in
        // the frame to the panel — in-process hitTest filtering can't give the
        // click back to the app underneath, so a top-center pill deadened the
        // browser's address bar (user report). `syncMouseInteractivity()`
        // flips this off only while the cursor is over the capsule itself.
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        // Click vs. drag is disambiguated manually in HUDHostingView (a tap
        // toggles dictation; a real drag calls performDrag), so AppKit's
        // whole-background dragging stays off.
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isFloatingPanel = true
        // Set after isFloatingPanel, which resets the level. `.floating`
        // keeps the pill under the Dock, the menu bar and Velora's alerts:
        // a capsule under the cursor stops ignoring the mouse, so any
        // higher (`.statusBar`) and it took their clicks. Same as 0.25.0.
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        // Velora is almost never the active app while the pill is hovered;
        // without this AppKit drops the standby tooltip.
        panel.allowsToolTipsWhenApplicationIsInactive = true

        let hosting = HUDHostingView(rootView: HUDView(model: model))
        hosting.capsuleHitRect = { [weak self] in self?.currentHitRect() ?? .zero }
        hosting.stripHitRect = { [weak self] in self?.currentStripRect() ?? .zero }
        hosting.chipHitRect = { [weak self] in self?.currentChipRect() ?? .zero }
        // Error and meeting states host real SwiftUI buttons — let SwiftUI own
        // the mouse there instead of the tap/drag interceptor.
        hosting.wantsNativeMouse = { [weak self] in
            self?.model.state.usesNativeMouseControls == true
        }
        hosting.onTap = { [weak self] in self?.onTap?() }
        hosting.onDragEnded = { [weak self] in self?.finalizeUserDrag() }
        hosting.menuProvider = { [weak self] in self?.buildContextMenu() }
        hosting.onContextMenuClosed = { [weak self] in self?.resetMenuTrackingIfIdle() }
        panel.contentView = hosting

        model.edge = HUDEdge.edge(
            for: AppConfig.shared.hudPosition, custom: AppConfig.shared.hudCustomEdge)

        // A persistent pill never re-shows, so it must re-anchor itself when
        // displays change (undock, resolution switch) — the transient HUD used
        // to self-heal on every show.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            if self.model.state == .standby {
                self.position()
            } else if !self.model.state.isHidden {
                self.needsPrefsReapply = true
            }
        }

        menuTrackingObservers = [
            NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.menuTrackingDidBegin()
            },
            NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.menuTrackingDidEnd()
            },
        ]
        // Clear any orphaned menu-tracking depth if AppKit dropped a nested
        // submenu's end notification during a Space transition, and resync
        // interactivity on the newly active Space.
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.resetMenuTrackingIfIdle()
            if self.panel.isVisible, !self.model.state.isHidden {
                self.syncMouseInteractivity()
            }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        for observer in menuTrackingObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        stopMouseSync()
    }

    // MARK: - Click-through

    /// Screen-coordinate rect of the capsule's interactive footprint (the
    /// state-dependent hit rect offset by the panel's frame). Pure geometry so
    /// the selftest can pin it.
    static func interactiveScreenRect(panelFrame: NSRect, hitRect: NSRect) -> NSRect {
        guard hitRect != .zero else { return .zero }
        return NSRect(
            x: panelFrame.minX + hitRect.minX,
            y: panelFrame.minY + hitRect.minY,
            width: hitRect.width, height: hitRect.height)
    }

    /// The interactive footprint (screen coords), recomputed only when its key
    /// (frame, state, edge, context) changes and reused on every other mouse
    /// move. Keeps the hot path a single `rect.contains` with no Core Text
    /// layout on the common (unchanged-key) path.
    private func interactiveRect() -> NSRect {
        hitRectCache.rect(for: HUDHitRectCache.Key(
            frame: panel.frame, state: model.state, edge: model.edge,
            context: model.sessionContext, standby: expandedStandby,
            timer: model.timerTier)
        ) { key in
            Self.interactiveScreenRect(
                panelFrame: key.frame,
                hitRect: Self.hitRect(
                    for: key.state, edge: key.edge, context: key.context,
                    standby: key.standby, timer: key.timer))
        }
    }

    /// The mode strip's footprint on screen, or `.zero` with none open.
    private func interactiveStripRect() -> NSRect {
        guard model.strip != nil else { return .zero }
        return stripRectCache.rect(for: HUDHitRectCache.Key(
            frame: panel.frame, state: model.state, edge: model.edge,
            context: model.sessionContext, standby: expandedStandby,
            timer: model.timerTier, strip: model.strip, stripAbove: model.stripAbove)
        ) { key in
            guard let strip = key.strip else { return .zero }
            return Self.interactiveScreenRect(
                panelFrame: key.frame,
                hitRect: Self.stripHitRect(
                    for: key.state, edge: key.edge, context: key.context,
                    standby: key.standby, timer: key.timer,
                    strip: strip, above: key.stripAbove))
        }
    }

    /// The widened idle pill's context while the pointer is over it.
    private var expandedStandby: HUDSessionContext? {
        model.pointerOverStandby ? model.standbyContext : nil
    }

    private func pointerIsOverHUD(_ point: NSPoint) -> Bool {
        interactiveRect().contains(point) || interactiveStripRect().contains(point)
    }

    /// Makes the panel interactive exactly while the cursor is over the
    /// capsule. Never flips mid-press: changing `ignoresMouseEvents` during a
    /// click or drag would yank the event stream out from under AppKit.
    private func syncMouseInteractivity() {
        guard menuTrackingDepth == 0 else {
            panel.ignoresMouseEvents = true
            return
        }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let mouse = NSEvent.mouseLocation
        let interactive = pointerIsOverHUD(mouse)
        // The idle pill widens while the pointer is over it. Tracked here, not
        // in SwiftUI, so the click region grows with the pill and the pointer
        // moving to its new edge never reads as leaving it.
        let overStandby = interactive && model.state == .standby
            && model.standbyContext != nil
        if model.pointerOverStandby != overStandby {
            model.pointerOverStandby = overStandby
        }
        if panel.ignoresMouseEvents != !interactive {
            panel.ignoresMouseEvents = !interactive
        }
    }

    /// Mouse-moved monitors give near-zero latency when the cursor approaches
    /// the capsule; the timer is the safety net for cases monitors miss (the
    /// system only generates move events some windows asked for). Runs only
    /// while the panel is on screen.
    private func startMouseSync() {
        guard menuTrackingDepth == 0 else {
            panel.ignoresMouseEvents = true
            return
        }
        if mouseSyncTimer == nil {
            let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
                self?.syncMouseInteractivity()
            }
            timer.tolerance = 0.015
            RunLoop.main.add(timer, forMode: .common)
            mouseSyncTimer = timer
        }
        if mouseMonitors.isEmpty {
            if let monitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged],
                handler: { [weak self] _ in self?.syncMouseInteractivity() }
            ) {
                mouseMonitors.append(monitor)
            }
            if let monitor = NSEvent.addLocalMonitorForEvents(
                matching: .mouseMoved,
                handler: { [weak self] event in
                    self?.syncMouseInteractivity()
                    return event
                }
            ) {
                mouseMonitors.append(monitor)
            }
            if let monitor = NSEvent.addGlobalMonitorForEvents(
                matching: .leftMouseDown,
                handler: { [weak self] _ in self?.recoverMissedTap() }
            ) {
                mouseMonitors.append(monitor)
            }
            if let monitor = NSEvent.addGlobalMonitorForEvents(
                matching: .rightMouseDown,
                handler: { [weak self] _ in self?.recoverMissedRightClick() }
            ) {
                mouseMonitors.append(monitor)
            }
        }
        syncMouseInteractivity()
    }

    private func menuTrackingDidBegin() {
        menuTrackingDepth += 1
        guard menuTrackingDepth == 1 else { return }
        // Remove the local event monitor and the common-mode timer instead of
        // merely making their callbacks no-op. AppKit should own every
        // mouse-moved event until the root menu and all submenus have closed.
        stopMouseSync()
    }

    private func menuTrackingDidEnd() {
        guard menuTrackingDepth > 0 else { return }
        menuTrackingDepth -= 1
        guard menuTrackingDepth == 0,
              panel.isVisible, !model.state.isHidden
        else { return }
        startMouseSync()
    }

    /// Safety valve against unbalanced `NSMenu.didBeginTrackingNotification`
    /// pairs (e.g. a submenu torn down mid-Space-switch): once the run loop is
    /// back outside `.eventTracking`, clear any leftover depth so the pill
    /// never stays permanently click-through.
    func resetMenuTrackingIfIdle() {
        guard menuTrackingDepth > 0,
              RunLoop.current.currentMode != .eventTracking
        else { return }
        menuTrackingDepth = 0
        if panel.isVisible, !model.state.isHidden {
            startMouseSync()
        }
    }

    /// A click can land in the instant between the cursor reaching the pill
    /// and the panel turning interactive (monitor latency / the timer gap).
    /// The window server has already routed that click to the app underneath
    /// — unrecoverable at the event level — but the tap INTENT isn't lost:
    /// a global mouse-down inside the standby pill still starts dictation
    /// (review finding). Standby only; session capsules host real controls
    /// (Retry) where a blind toggle would be wrong.
    private func recoverMissedTap() {
        guard panel.ignoresMouseEvents, model.state == .standby else { return }
        guard interactiveRect().contains(NSEvent.mouseLocation) else { return }
        panel.ignoresMouseEvents = false  // the cursor is on the pill now
        onTap?()
    }

    /// Same race recovery for right-clicks — especially noticeable on the small
    /// 64×30 minimized standby pill where a quick move + right-click can land
    /// before `syncMouseInteractivity` flips `ignoresMouseEvents` off.
    private func recoverMissedRightClick() {
        guard panel.ignoresMouseEvents, menuTrackingDepth == 0,
              panel.isVisible, !model.state.isHidden
        else { return }
        let mouse = NSEvent.mouseLocation
        guard interactiveRect().contains(mouse) else { return }
        panel.ignoresMouseEvents = false
        guard let hosting = panel.contentView as? HUDHostingView<HUDView> else { return }
        let windowPoint = panel.convertPoint(fromScreen: mouse)
        let viewPoint = hosting.convert(windowPoint, from: nil)
        DispatchQueue.main.async { [weak self, weak hosting] in
            guard let self, let hosting,
                  self.panel.isVisible, !self.model.state.isHidden
            else { return }
            hosting.presentContextMenu(at: viewPoint)
        }
    }

    private func stopMouseSync() {
        mouseSyncTimer?.invalidate()
        mouseSyncTimer = nil
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
        panel.ignoresMouseEvents = true
    }

    /// Called by the hosting view when a user drag of the capsule finishes
    /// (`performDrag` returned). Re-anchors the capsule to the screen edge it
    /// was dropped near — so later width changes grow toward open space, never
    /// off-screen — and persists the spot (plus its anchor) as Custom.
    private func finalizeUserDrag() {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let size = HUDView.capsuleMetrics(for: model.state, context: model.sessionContext).size
        let capsule = NSRect(
            x: panel.frame.minX + Self.capsuleMinX(edge: model.edge, capsuleWidth: size.width),
            y: panel.frame.midY - size.height / 2,
            width: size.width, height: size.height)

        let visible = screen.visibleFrame
        let anchor = Self.customAnchor(capsule: capsule, visible: visible)
        panel.setFrameOrigin(anchor.panelOrigin)
        model.edge = anchor.edge

        AppConfig.shared.hudCustomOrigin = Self.customFraction(
            panelOrigin: anchor.panelOrigin, edge: anchor.edge, visible: visible)
        AppConfig.shared.hudCustomEdge = anchor.edge
        AppConfig.shared.hudPosition = .custom
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
    }

    /// The persisted form of a custom spot: the standby pill's CENTER as a
    /// fraction (0…1) of the visible frame. The pill center is used — not the
    /// panel origin, which legitimately overhangs the screen by a fixed point
    /// amount — because a fixed overhang stored as a fraction would scale on a
    /// different-sized display and push the capsule off-screen (review
    /// finding). A center fraction restores on-screen on any display.
    static func customFraction(
        panelOrigin: NSPoint, edge: HUDEdge, visible: NSRect
    ) -> CGPoint {
        let pill = HUDGeometry.standbySize
        let midX = panelOrigin.x + capsuleMinX(edge: edge, capsuleWidth: pill.width)
            + pill.width / 2
        let midY = panelOrigin.y + panelSize.height / 2
        return CGPoint(
            x: min(max((midX - visible.minX) / max(1, visible.width), 0), 1),
            y: min(max((midY - visible.minY) / max(1, visible.height), 0), 1))
    }

    /// Rebuilds the pill rect a stored fraction describes on `visible`. Feed
    /// it back through `customAnchor` to place the panel — that re-derives the
    /// growth anchor and re-clamps for THIS screen, so a spot saved on one
    /// display can never restore off-screen on another.
    static func customPillRect(fraction: CGPoint, visible: NSRect) -> NSRect {
        let pill = HUDGeometry.standbySize
        return NSRect(
            x: visible.minX + fraction.x * visible.width - pill.width / 2,
            y: visible.minY + fraction.y * visible.height - pill.height / 2,
            width: pill.width, height: pill.height)
    }

    /// Where a dragged pill settles: the growth anchor and panel origin for a
    /// capsule dropped at `capsule` (screen coordinates). Pure geometry so the
    /// selftest can pin it.
    ///
    /// The anchor is chosen so the widest session capsule
    /// (`maxListeningWidth`) can grow from the drop point without leaving the
    /// visible frame — near the right edge it grows leftward, and vice versa.
    /// The drop is clamped so the pill itself (and the full-height capsule)
    /// stays on screen; the capsule does not move otherwise.
    static func customAnchor(
        capsule: NSRect, visible: NSRect
    ) -> (edge: HUDEdge, panelOrigin: NSPoint) {
        let inset = VeloraSpacing.xl
        let halfMax = HUDGeometry.maxListeningWidth / 2
        let roomLeft = capsule.midX - visible.minX
        let roomRight = visible.maxX - capsule.midX

        let edge: HUDEdge
        if roomRight < halfMax + inset, roomLeft < halfMax + inset {
            edge = roomLeft < roomRight ? .leading : .trailing  // tiny screen
        } else if roomRight < halfMax + inset {
            edge = .trailing
        } else if roomLeft < halfMax + inset {
            edge = .leading
        } else {
            edge = .center
        }

        // Panel x per anchor. Edge anchors keep the capsule's screen-side edge
        // `panelEdgePadding` from the screen edge at the closest drop, which
        // puts the panel exactly flush with the visible frame.
        let panelX: CGFloat
        switch edge {
        case .trailing:
            let maxX = min(
                max(capsule.maxX, visible.minX + inset + capsule.width),
                visible.maxX - HUDGeometry.panelEdgePadding)
            panelX = maxX + HUDGeometry.panelEdgePadding - panelSize.width
        case .leading:
            let minX = min(
                max(capsule.minX, visible.minX + HUDGeometry.panelEdgePadding),
                visible.maxX - inset - capsule.width)
            panelX = minX - HUDGeometry.panelEdgePadding
        case .center:
            let midX = min(
                max(capsule.midX, visible.minX + inset + halfMax),
                visible.maxX - inset - halfMax)
            panelX = midX - panelSize.width / 2
        }

        // Vertically the capsule is centered in the panel; clamp so the
        // full-height (session) capsule stays inside the visible frame.
        let halfHeight = HUDGeometry.height / 2
        let midY = min(
            max(capsule.midY, visible.minY + inset + halfHeight),
            visible.maxY - inset - halfHeight)
        return (edge, NSPoint(x: panelX, y: midY - panelSize.height / 2))
    }

    /// Leading x of the capsule inside the panel for an edge anchor.
    static func capsuleMinX(edge: HUDEdge, capsuleWidth: CGFloat) -> CGFloat {
        switch edge {
        case .leading:
            return HUDGeometry.panelEdgePadding
        case .center:
            return (panelSize.width - capsuleWidth) / 2
        case .trailing:
            return panelSize.width - HUDGeometry.panelEdgePadding - capsuleWidth
        }
    }

    /// Re-reads the position + always-visible preferences and applies them:
    /// shows/hides the standby pill and repositions it while idle. While a
    /// session is on screen the change is deferred — moving or re-anchoring
    /// the capsule mid-recording would jump it to a spot that matches no
    /// preset (the panel itself can't be safely moved while visible).
    func applyPreferences() {
        // "Hide Pill" is honoured immediately, session or not: the user
        // asked for the surface to go away, so the mid-session deferral
        // below (which protects placement, not visibility) does not apply.
        guard pillEnabled else {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            stopMouseSync()
            panel.orderOut(nil)
            return
        }
        guard model.state.isAvailable || !panel.isVisible else {
            needsPrefsReapply = true
            return
        }
        needsPrefsReapply = false
        model.edge = HUDEdge.edge(
            for: AppConfig.shared.hudPosition, custom: AppConfig.shared.hudCustomEdge)

        // The pill was closed mid-session (listening, meeting, a prompt…) and
        // "Show Pill" just came back on: re-run the current state so the
        // session's capsule re-orders front instead of staying invisible
        // until the next state change.
        if !model.state.isHidden, model.state != .standby, !panel.isVisible {
            transition(to: model.state)
            return
        }
        if AppConfig.shared.hudAlwaysVisible {
            if model.state.isHidden {
                transition(to: .standby)
            } else if model.state == .standby, !panel.isVisible {
                // The pill was closed while idle and "Show pill" just came
                // back on: a standby→standby transition re-orders it front.
                transition(to: .standby)
            } else if model.state == .standby {
                position()
            }
        } else if model.state == .standby {
            transition(to: .hidden(.cancel))
        }
    }

    /// Moves the HUD to a new state, showing/hiding the panel as needed.
    /// Never repositions while a session is visible. When the standby pill is
    /// enabled, "hidden" resolves to the pill instead of ordering out.
    func transition(to newState: HUDState) {
        // A question stays up until it is answered. If a meeting pill took its
        // place, Return would approve something nobody can see.
        if case .actionConfirm = model.state, isAsking() {
            guard case .actionConfirm = newState else { return }
        }
        let target: HUDState = (newState.isHidden && AppConfig.shared.hudAlwaysVisible)
            ? .standby
            : newState

        hideWorkItem?.cancel()
        hideWorkItem = nil

        // The one place the panel is shown. With "Show pill" off the state
        // machine still runs (dictation, sounds, meeting flows all depend on
        // it) but nothing ever orders the panel front:
        //
        //     state → transition ─┬─ hudVisible ── position + orderFront
        //                         └─ closed ───── orderOut, no mouse sync
        // A question shows even with the pill off: it needs an answer.
        let pillClosed: Bool
        if case .actionConfirm = target { pillClosed = false } else { pillClosed = !pillEnabled }
        if !target.isHidden, !pillClosed, ordersWindow {
            let promptShouldFollowMainDisplay: Bool = {
                guard AppConfig.shared.hudPosition != .custom,
                      model.state.isAvailable else { return false }
                if case .meetingSuggestion = target { return true }
                return false
            }()
            if model.state.isHidden || !panel.isVisible || promptShouldFollowMainDisplay {
                position()
            }
            panel.orderFrontRegardless()  // shows without activating Velora
        }

        model.state = target
        // Standby is the state a new user meets cold: the tooltip says what
        // a click and a right-click do. Set on the AppKit view, not with
        // SwiftUI `.help`, which would also replace the capsule's
        // accessibility hint.
        panel.contentView?.toolTip = target == .standby ? Self.standbyToolTip : nil

        if pillClosed {
            // An invisible panel must never be interactive either.
            stopMouseSync()
            panel.orderOut(nil)
        } else if target.isHidden {
            // Keep the panel on screen long enough for the exit animation.
            let item = DispatchWorkItem { [weak self] in
                self?.stopMouseSync()
                self?.panel.orderOut(nil)
            }
            hideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
        } else {
            // A capsule may have appeared or resized under a stationary
            // cursor — recompute interactivity now, not on the next move.
            startMouseSync()
        }

        // A placement change made mid-session applies once the HUD settles.
        if needsPrefsReapply, target.isAvailable {
            applyPreferences()
        }
        if target.isAvailable {
            onAvailable?()
        }
    }

    /// Shows or hides the mode strip beside the pill. It sits above the
    /// capsule, or below it where a screen's top edge leaves no room, and
    /// takes the pointer while it is up.
    func setStrip(_ strip: HUDModeStrip?) {
        guard model.strip != strip else { return }
        if strip != nil {
            model.stripAbove = stripFitsAbove()
        }
        model.strip = strip
        if panel.isVisible { startMouseSync() }
    }

    /// Whether the pill may be shown at all (the user can close it).
    var canShow: Bool { pillEnabled }

    /// True while the pointer is over the pill or the strip.
    var pointerIsOverHUD: Bool {
        panel.isVisible && pointerIsOverHUD(NSEvent.mouseLocation)
    }

    /// Whether the strip fits between the capsule and the top of the screen.
    private func stripFitsAbove() -> Bool {
        guard let screen = panel.screen ?? NSScreen.main else { return true }
        let capsule = HUDView.capsuleMetrics(
            for: model.state, context: model.sessionContext,
            standby: expandedStandby, timer: model.timerTier).size
        let capsuleTop = panel.frame.midY + capsule.height / 2
        let needed = HUDGeometry.stripGap + HUDGeometry.stripHeight + VeloraSpacing.m
        return screen.visibleFrame.maxY - capsuleTop >= needed
    }

    /// Places the panel per the position preference; capsule edges keep a
    /// 20 pt inset from the visible frame (above the Dock / below the menubar,
    /// clear of screen corners).
    private func position() {
        // A dragged spot belongs to the screen the pill was dropped on, so
        // custom positions restore against the panel's own screen — restoring
        // against NSScreen.main teleported the pill to whichever display held
        // key focus (review finding). Presets keep following the main screen.
        let isCustom = AppConfig.shared.hudPosition == .custom
        guard let screen = (isCustom ? panel.screen : nil)
            ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let inset = VeloraSpacing.xl
        let centerX = visible.midX - Self.panelSize.width / 2
        // The capsule is centered vertically in the panel; corner presets
        // account for the horizontal padding between capsule and panel edge.
        let capsuleInset = (Self.panelSize.height - HUDGeometry.height) / 2
        let leftX = visible.minX + inset - HUDGeometry.panelEdgePadding
        let rightX = visible.maxX - inset + HUDGeometry.panelEdgePadding - Self.panelSize.width
        let bottomY = visible.minY + inset - capsuleInset
        let topY = visible.maxY - inset - HUDGeometry.height - capsuleInset

        let origin: NSPoint
        switch AppConfig.shared.hudPosition {
        case .bottomCenter:
            origin = NSPoint(x: centerX, y: bottomY)
        case .bottomLeft:
            origin = NSPoint(x: leftX, y: bottomY)
        case .bottomRight:
            origin = NSPoint(x: rightX, y: bottomY)
        case .topCenter:
            origin = NSPoint(x: centerX, y: topY)
        case .topLeft:
            origin = NSPoint(x: leftX, y: topY)
        case .topRight:
            origin = NSPoint(x: rightX, y: topY)
        case .custom:
            if let frac = AppConfig.shared.hudCustomOrigin {
                let anchor = Self.customAnchor(
                    capsule: Self.customPillRect(fraction: frac, visible: visible),
                    visible: visible)
                // The re-derived anchor is authoritative for this screen (the
                // drop screen may have been a different size or shape).
                model.edge = anchor.edge
                AppConfig.shared.hudCustomEdge = anchor.edge
                origin = anchor.panelOrigin
            } else {  // custom with no stored origin yet → bottom center
                origin = NSPoint(x: centerX, y: bottomY)
            }
        }
        panel.setFrameOrigin(origin)
        syncMouseInteractivity()
        veloraLog(String(
            format: "Velora: HUD position=%@ origin=(%.0f, %.0f) frame=%@",
            AppConfig.shared.hudPosition.rawValue, origin.x, origin.y,
            NSStringFromRect(panel.frame)))
    }

    // MARK: - Hit testing

    private func currentHitRect() -> NSRect {
        Self.hitRect(
            for: model.state, edge: model.edge, context: model.sessionContext,
            standby: expandedStandby, timer: model.timerTier)
    }

    /// The strip's rect in panel coordinates (bottom-left origin), or `.zero`.
    private func currentStripRect() -> NSRect {
        guard let strip = model.strip else { return .zero }
        return Self.stripHitRect(
            for: model.state, edge: model.edge, context: model.sessionContext,
            standby: expandedStandby, timer: model.timerTier,
            strip: strip, above: model.stripAbove)
    }

    /// The chip's rect in panel coordinates: the part of the pill that is a
    /// button (it opens the mode strip) rather than the dictation click.
    private func currentChipRect() -> NSRect {
        Self.chipHitRect(
            for: model.state, edge: model.edge, context: model.sessionContext,
            standby: expandedStandby, timer: model.timerTier)
    }

    /// The capsule's interactive footprint inside the panel for a state —
    /// sized from the state's ACTUAL capsule geometry plus a small grace
    /// margin. An oversized rect is an invisible click-to-record strip over
    /// the frontmost app (the `.inserted` circle is 56 pt, not 420).
    static func hitRect(
        for state: HUDState, edge: HUDEdge, context: HUDSessionContext?,
        standby: HUDSessionContext? = nil, timer: HUDGeometry.TimerTier = .minutes
    ) -> NSRect {
        if state.isHidden { return .zero }
        let capsule = HUDView.capsuleMetrics(
            for: state, context: context, standby: standby, timer: timer).size
        let width = capsule.width + VeloraSpacing.s
        let height = capsule.height + VeloraSpacing.m
        let x = capsuleMinX(edge: edge, capsuleWidth: capsule.width) - VeloraSpacing.xs
        let y = (panelSize.height - height) / 2
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// The mode strip's footprint, reaching down to the capsule so the pointer
    /// can cross the gap between them without the panel going click-through.
    static func stripHitRect(
        for state: HUDState, edge: HUDEdge, context: HUDSessionContext?,
        standby: HUDSessionContext? = nil, timer: HUDGeometry.TimerTier = .minutes,
        strip: HUDModeStrip, above: Bool
    ) -> NSRect {
        let capsule = HUDView.capsuleMetrics(
            for: state, context: context, standby: standby, timer: timer).size
        let width = HUDGeometry.stripWidth(strip)
        let x = capsuleMinX(edge: edge, capsuleWidth: width)
        let reach = HUDGeometry.stripGap + HUDGeometry.stripHeight
        let nearEdge = capsule.height / 2
        // Panel coordinates grow upward: "above" is the larger y.
        let y = above
            ? panelSize.height / 2 + nearEdge
            : panelSize.height / 2 - nearEdge - reach
        return NSRect(x: x, y: y, width: width, height: reach)
    }

    /// The part of the pill that is a button, in panel coordinates; `.zero`
    /// when the chip is plain.
    static func chipHitRect(
        for state: HUDState, edge: HUDEdge, context: HUDSessionContext?,
        standby: HUDSessionContext? = nil, timer: HUDGeometry.TimerTier = .minutes
    ) -> NSRect {
        let capsule = HUDView.capsuleMetrics(
            for: state, context: context, standby: standby, timer: timer).size
        let local: CGRect
        switch state {
        case .standby:
            guard let standby else { return .zero }
            local = CGRect(
                x: HUDGeometry.standbyInset, y: 0,
                width: HUDGeometry.standbyChipWidth(standby), height: capsule.height)
        case .listening, .transcribing:
            guard let context, context.switchable else { return .zero }
            if context.livePreview {
                // The footer's chip plate: dot, then the chip, 38 pt tall.
                local = CGRect(
                    x: HUDGeometry.liveChipOriginX, y: capsule.height - HUDGeometry.liveFooterHeight,
                    width: HUDGeometry.chipWidth(for: context, limit: HUDGeometry.liveChipLimit)
                        + HUDGeometry.liveChipPadding * 2,
                    height: HUDGeometry.liveFooterHeight)
            } else {
                local = CGRect(
                    x: HUDGeometry.contentInsetH, y: HUDGeometry.contentInsetV,
                    width: HUDGeometry.chipWidth(for: context),
                    height: HUDGeometry.waveformSize.height)
            }
        default:
            return .zero
        }
        // Capsule-local coordinates run down from the top; the panel's run up.
        let minX = capsuleMinX(edge: edge, capsuleWidth: capsule.width)
        let capsuleBottom = (panelSize.height - capsule.height) / 2
        return NSRect(
            x: minX + local.minX, y: capsuleBottom + capsule.height - local.maxY,
            width: local.width, height: local.height)
    }

    /// The rule offer's Yes and No buttons in panel coordinates, or nil for
    /// any other state.
    static func ruleOfferAnswerRects(
        for state: HUDState, edge: HUDEdge
    ) -> (yes: NSRect, no: NSRect)? {
        guard case .ruleOffer = state else { return nil }
        let capsule = HUDView.capsuleMetrics(for: state, context: nil).size
        let local = HUDGeometry.ruleOfferAnswerRects(capsule: capsule)
        let minX = capsuleMinX(edge: edge, capsuleWidth: capsule.width)
        let capsuleBottom = (panelSize.height - capsule.height) / 2
        func place(_ rect: CGRect) -> NSRect {
            NSRect(x: minX + rect.minX, y: capsuleBottom + capsule.height - rect.maxY,
                   width: rect.width, height: rect.height)
        }
        return (place(local.yes), place(local.no))
    }

    // MARK: - Context menu

    /// Internal (not private) so the selftest can pin the menu's contents.
    func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let meetingRecording = menuHooks?.isMeetingRecording() ?? false
        let recording = menuHooks?.isRecording() ?? false
        let toggleTitle = meetingRecording
            ? "Stop Meeting Recording"
            : (recording ? "Stop Dictation" : "Start Dictation")
        let toggle = NSMenuItem(
            title: toggleTitle,
            action: meetingRecording ? #selector(menuStopMeeting) : #selector(menuToggleDictation),
            keyEquivalent: "")
        toggle.target = self
        toggle.attributedTitle = NSAttributedString(
            string: toggleTitle,
            attributes: [.font: NSFont.systemFont(
                ofSize: NSFont.systemFontSize(for: .regular), weight: .semibold)])
        menu.addItem(toggle)

        // Final order (owner decision 2026-09-25): one toggle, the input
        // choices, then the window and the one way to hide the pill.
        //
        //     Start Dictation
        //     ─
        //     Microphone ▸
        //     Recent Transcriptions ▸   (only when there are some)
        //     ─
        //     Open Velora
        //     Hide Pill                 (inverse of the menubar's Show Pill)
        //
        // Quit is gone: the menubar and the app menu both carry it, and a
        // second way to make the pill vanish read as a duplicate. The old
        // "no way to quit from the pill" case stays covered: Open Velora
        // makes the app .regular (AppActivation, MainMenu.swift), which
        // brings the app menu and ⌘Q. Do not re-add Quit here.
        menu.addItem(.separator())

        // Microphone choice, mirroring Settings → Dictation (user ask: pick
        // the mic straight from the pill, e.g. keep the MacBook mic while
        // AirPods are connected).
        let mic = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        mic.submenu = microphoneSubmenu()
        menu.addItem(mic)

        // Recent transcriptions live in a single hover submenu, not five inline
        // rows each carrying their own Copy/Insert child menu. The old layout
        // both cluttered the top level and thrashed submenus open and closed as
        // the cursor tracked down the list (user report: "cluttered… glitchy").
        // Now one "Recent Transcriptions" parent reveals the list on hover and a
        // click copies the entry straight to the clipboard.
        let recents = (menuHooks?.recents() ?? []).filter {
            !$0.final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let latest = recents.first, menuHooks?.fixRecent != nil {
            let fix = NSMenuItem(title: "Fix last dictation…", action: #selector(fixRecentAction(_:)), keyEquivalent: "")
            fix.target = self
            fix.representedObject = RecordBox(latest)
            menu.addItem(fix)
        }
        if !recents.isEmpty {
            let parent = NSMenuItem(
                title: "Recent Transcriptions", action: nil, keyEquivalent: "")
            let recentsMenu = NSMenu()
            recentsMenu.autoenablesItems = false
            let hint = NSMenuItem(title: "Click to copy", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            recentsMenu.addItem(hint)
            recentsMenu.addItem(.separator())
            for record in recents.prefix(8) {
                let item = NSMenuItem(
                    title: Self.truncate(record.final, to: 52),
                    action: #selector(copyRecent(_:)), keyEquivalent: "")
                item.target = self
                item.toolTip = record.final
                item.representedObject = RecordBox(record)
                recentsMenu.addItem(item)
            }
            parent.submenu = recentsMenu
            menu.addItem(parent)
        }

        menu.addItem(.separator())

        // Placement has no menu any more: dragging the pill is the one way
        // to move it (the drop persists `hudPosition = .custom`).
        let open = NSMenuItem(
            title: "Open Velora", action: #selector(openMainAction), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let hide = NSMenuItem(
            title: "Hide Pill", action: #selector(hidePill), keyEquivalent: "")
        hide.target = self
        menu.addItem(hide)

        return menu
    }

    /// NSMenuItem.representedObject needs a class; DictationRecord is a struct.
    private final class RecordBox: NSObject {
        let record: DictationRecord
        init(_ record: DictationRecord) { self.record = record }
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        let flattened = text.replacingOccurrences(of: "\n", with: " ")
        guard flattened.count > limit else { return flattened }
        return String(flattened.prefix(limit - 1)) + "…"
    }

    @objc private func menuToggleDictation() {
        menuHooks?.toggleDictation()
    }

    @objc private func menuStopMeeting() {
        menuHooks?.stopMeeting()
    }

    @objc private func fixRecentAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? RecordBox else { return }
        menuHooks?.fixRecent?(box.record)
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? RecordBox else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(box.record.final, forType: .string)
        OwnPasteboardWrites.note(pasteboard)
    }

    @objc private func openMainAction() {
        menuHooks?.openMain()
    }

    /// "Hide Pill": flips "Show pill" off. The prefs notification reaches
    /// `applyPreferences`, which orders the panel out; the menubar's "Show
    /// Pill" checkbox and Settings › General bring it back.
    @objc private func hidePill() {
        AppConfig.shared.hudVisible = false
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
    }

    /// The Microphone submenu: System Default, every connected device, the
    /// active device's Exclude action, and the Excluded Microphones group.
    /// The shape comes from `HUDMicrophoneMenuBuilder`, so it can be pinned by a
    /// test with no hardware and no running panel.
    private func microphoneSubmenu() -> NSMenu {
        let config = AppConfig.shared
        let devices = AudioInputDevices.displayList()
        let chosenUID = config.inputDeviceUID
        let excludedUIDs = config.excludedInputDeviceUIDs
        let resolvedUID = MicrophoneSelection.resolve(MicrophoneSelection.Ladder(
            chosenUID: chosenUID,
            systemDefaultUID: AudioInputDevices.systemDefaultUID(),
            lastUsedUID: config.inputDeviceLastUID,
            recentUIDs: config.recentInputDeviceUIDs,
            excludedUIDs: excludedUIDs,
            connectedUIDs: devices.map(\.uid),
            bluetoothUIDs: devices.filter(\.isBluetooth).map(\.uid)))?.uid
        let plan = HUDMicrophoneMenuBuilder.plan(
            devices: devices, chosenUID: chosenUID,
            excludedUIDs: excludedUIDs, resolvedUID: resolvedUID)

        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for row in plan.rows {
            if row.kind == .excludedGroup {
                let parent = microphoneMenuItem(for: row)
                let children = NSMenu()
                children.autoenablesItems = false
                for child in plan.excludedRows {
                    children.addItem(microphoneMenuItem(for: child))
                }
                parent.submenu = children
                submenu.addItem(parent)
                continue
            }
            submenu.addItem(microphoneMenuItem(for: row))
        }
        return submenu
    }

    private func microphoneMenuItem(for row: HUDMicrophoneRow) -> NSMenuItem {
        if case .separator = row.kind { return .separator() }

        let action: Selector?
        switch row.kind {
        case .systemDefault, .device:
            action = #selector(selectMicrophone(_:))
        case .exclude:
            action = #selector(excludeMicrophone(_:))
        case .reenable:
            action = #selector(reenableMicrophone(_:))
        case .excludedGroup, .missingChosen, .separator:
            action = nil
        }

        let item = NSMenuItem(title: row.title, action: action, keyEquivalent: "")
        if action != nil { item.target = self }
        item.state = row.state ? .on : .off
        // A parent row has no action of its own; it must stay enabled so its
        // submenu can open. Disabled rows come from the builder instead.
        item.isEnabled = row.enabled
        switch row.kind {
        case .device(let uid), .exclude(let uid), .reenable(let uid),
             .missingChosen(let uid):
            item.representedObject = uid
        case .systemDefault, .excludedGroup, .separator:
            break
        }
        if case .reenable = row.kind {
            item.toolTip = "Click to allow this microphone again"
        }
        return item
    }

    /// representedObject is the device UID; nil (the System Default item)
    /// clears the pin. Applies at the next capture start.
    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        AppConfig.shared.inputDeviceUID = sender.representedObject as? String
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
    }

    /// Stop auto-selecting this device. Excluding the microphone the user had
    /// explicitly picked also clears that pick, so it falls back to the ladder
    /// instead of staying pinned to a device it will no longer open.
    @objc private func excludeMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        let config = AppConfig.shared
        let next = HUDMicrophoneExclusion.excluding(uid, from: HUDMicrophoneExclusion.State(
            chosenUID: config.inputDeviceUID,
            excludedUIDs: config.excludedInputDeviceUIDs))
        config.excludedInputDeviceUIDs = next.excludedUIDs
        if config.inputDeviceUID != next.chosenUID {
            config.inputDeviceUID = next.chosenUID
        }
        veloraLog("Velora: excluded microphone \(uid) from the pill menu")
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
    }

    @objc private func reenableMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        let config = AppConfig.shared
        config.excludedInputDeviceUIDs = HUDMicrophoneExclusion.reenabling(
            uid, from: HUDMicrophoneExclusion.State(
                chosenUID: config.inputDeviceUID,
                excludedUIDs: config.excludedInputDeviceUIDs)).excludedUIDs
        veloraLog("Velora: allowed microphone \(uid) again from the pill menu")
        NotificationCenter.default.post(name: .veloraHUDPrefsChanged, object: nil)
    }

}

/// Memoizes the HUD's interactive hit rect, recomputing only when its key
/// changes. The rect is a pure function of (panel frame, HUD state, edge,
/// session context); keying on the whole tuple means any change that could
/// move or resize the capsule — including a window-server frame relocation on
/// display reconfiguration — forces a recompute on the next lookup, with no
/// separate invalidation step to forget. Extracted from HUDPanel so the
/// selftest can drive it directly: prime it, change one key field, and assert
/// the expensive provider re-runs exactly on a miss and not on a hit.
final class HUDHitRectCache {
    struct Key: Equatable {
        let frame: NSRect
        let state: HUDState
        let edge: HUDEdge
        let context: HUDSessionContext?
        var standby: HUDSessionContext? = nil
        var timer: HUDGeometry.TimerTier = .minutes
        var strip: HUDModeStrip? = nil
        var stripAbove = true
    }

    private var key: Key?
    private var rect: NSRect = .zero
    /// Number of times `compute` actually ran — lets a test prove the hot path
    /// (unchanged key) does not re-invoke the Core Text width measurement.
    private(set) var recomputeCount = 0

    /// Returns the memoized rect for `key`, invoking `compute` only on a miss.
    func rect(for key: Key, compute: (Key) -> NSRect) -> NSRect {
        if self.key == key { return rect }
        rect = compute(key)
        self.key = key
        recomputeCount += 1
        return rect
    }
}

/// Hosting view that is transparent to the mouse everywhere except the capsule
/// and disambiguates click (toggle dictation), drag (move the pill), and
/// right-click (quick-actions menu). The empty panel margins pass clicks
/// straight through to whatever is underneath.
private final class HUDHostingView<Content: View>: NSHostingView<Content> {
    /// Current interactive capsule footprint (state-dependent).
    var capsuleHitRect: (() -> NSRect)?
    /// The mode strip's footprint; SwiftUI owns every click inside it.
    var stripHitRect: (() -> NSRect)?
    /// The chip on the pill, a button inside an otherwise dictation-click pill.
    var chipHitRect: (() -> NSRect)?
    /// True when SwiftUI should own mouse events (error state's Retry button).
    var wantsNativeMouse: (() -> Bool)?
    var onTap: (() -> Void)?
    /// Fires once when a capsule drag finishes (`performDrag` returned).
    var onDragEnded: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    var onContextMenuClosed: (() -> Void)?

    private var pressStart: NSPoint?
    private var didDrag = false
    /// The press began on a SwiftUI control (a whole error pill, the mode
    /// strip, the chip), so SwiftUI keeps the drag and the release too, even
    /// if the pill reshapes under the pointer.
    private var pressIsNative = false

    override var mouseDownCanMoveWindow: Bool { false }

    /// The pill reacts to the first click even though the panel never
    /// becomes key (it's a non-activating overlay).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Whether SwiftUI, not the dictation tap/drag logic, owns a click at
    /// `point` (window coordinates): states made of buttons, the mode strip,
    /// and the chip.
    private func swiftUIOwns(_ point: NSPoint) -> Bool {
        if wantsNativeMouse?() == true { return true }
        if (stripHitRect?() ?? .zero).contains(point) { return true }
        return (chipHitRect?() ?? .zero).contains(point)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let capsule = capsuleHitRect?() ?? .zero
        guard capsule.contains(point) || (stripHitRect?() ?? .zero).contains(point) else {
            return nil
        }
        // In non-button states (standby pill, listening, transcribing…), claim
        // the hit directly so hidden `.opacity(0)` SwiftUI buttons or macOS 26+
        // glass subviews cannot swallow right-clicks or drags.
        if swiftUIOwns(point) {
            return super.hitTest(point) ?? self
        }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let location = event.locationInWindow
        guard (capsuleHitRect?() ?? .zero).contains(location) else { return nil }
        return menuProvider?()
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            let location = event.locationInWindow
            if (capsuleHitRect?() ?? .zero).contains(location) {
                presentContextMenu(at: convert(location, from: nil))
                return
            }
        }
        pressIsNative = swiftUIOwns(event.locationInWindow)
        if pressIsNative {
            super.mouseDown(with: event)
            return
        }
        pressStart = event.locationInWindow
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        if pressIsNative {
            super.mouseDragged(with: event)
            return
        }
        guard let start = pressStart, !didDrag else { return }
        let location = event.locationInWindow
        // A 3 pt slop keeps shaky clicks from turning into drags.
        if hypot(location.x - start.x, location.y - start.y) > 3 {
            didDrag = true
            // performDrag runs the whole drag session synchronously; when it
            // returns, the capsule is at its new home.
            window?.performDrag(with: event)
            onDragEnded?()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if pressIsNative {
            pressIsNative = false
            super.mouseUp(with: event)
            return
        }
        if pressStart != nil, !didDrag, event.clickCount == 1 {
            onTap?()
        }
        pressStart = nil
        didDrag = false
    }

    override func rightMouseDown(with event: NSEvent) {
        guard (capsuleHitRect?() ?? .zero).contains(event.locationInWindow) else { return }
        presentContextMenu(at: convert(event.locationInWindow, from: nil))
    }

    func presentContextMenu(at location: NSPoint) {
        guard let menu = menuProvider?() else { return }
        // Anchor directly to this view inside the `.fullScreenAuxiliary` panel:
        // `NSMenu.popUpContextMenu(_:with:for:)` fails silently over native
        // full-screen Spaces when Velora is inactive.
        menu.popUp(positioning: nil, at: location, in: self)
        onContextMenuClosed?()
    }
}

// MARK: - Microphone submenu shape

/// One row of the pill's Microphone submenu, described without AppKit so the
/// shape can be pinned by a test with no hardware and no running panel.
struct HUDMicrophoneRow: Equatable {
    enum Kind: Equatable {
        case systemDefault
        case device(uid: String)
        /// The chosen device is not connected: shown, checked, not clickable.
        case missingChosen(uid: String)
        /// Stop auto-selecting this device.
        case exclude(uid: String)
        /// The parent row of the excluded group.
        case excludedGroup
        /// Allow an excluded device again.
        case reenable(uid: String)
        case separator
    }

    let kind: Kind
    let title: String
    let state: Bool
    let enabled: Bool

    static let separator = HUDMicrophoneRow(
        kind: .separator, title: "", state: false, enabled: false)
}

/// The Microphone submenu's contents, as data.
///
/// The excluded list is a group rather than a per-device toggle because a
/// toggle on every row doubles the menu; one group keeps the common case
/// (picking a microphone) unchanged and makes an exclusion reversible in one
/// click.
enum HUDMicrophoneMenuBuilder {
    static let excludedGroupTitle = "Excluded Microphones"

    struct Plan: Equatable {
        var rows: [HUDMicrophoneRow] = []
        /// Children of the `.excludedGroup` row; empty when nothing is excluded.
        var excludedRows: [HUDMicrophoneRow] = []
    }

    static func plan(
        devices: [AudioInputDevices.Device],
        chosenUID: String?,
        excludedUIDs: [String],
        resolvedUID: String?
    ) -> Plan {
        let excluded = Set(excludedUIDs)
        var rows: [HUDMicrophoneRow] = [
            HUDMicrophoneRow(
                kind: .systemDefault, title: "System Default",
                state: chosenUID == nil, enabled: true)
        ]
        // An excluded device is not offered as a pick: selecting it would pin a
        // microphone the ladder refuses to open. It lives in the Excluded
        // Microphones group instead, where one click allows it again.
        let selectable = devices.filter { !excluded.contains($0.uid) }
        if !selectable.isEmpty { rows.append(.separator) }
        for device in selectable {
            rows.append(HUDMicrophoneRow(
                kind: .device(uid: device.uid), title: device.name,
                state: chosenUID == device.uid, enabled: true))
        }
        if let chosenUID, !devices.contains(where: { $0.uid == chosenUID }) {
            rows.append(HUDMicrophoneRow(
                kind: .missingChosen(uid: chosenUID),
                title: "Chosen Microphone (Not Connected)",
                state: true, enabled: false))
        }

        if let active = excludableDevice(
            devices: devices, chosenUID: chosenUID,
            resolvedUID: resolvedUID, excluded: excluded) {
            rows.append(.separator)
            rows.append(HUDMicrophoneRow(
                kind: .exclude(uid: active.uid), title: "Exclude \(active.name)",
                state: false, enabled: true))
        }

        var excludedRows: [HUDMicrophoneRow] = []
        if !excludedUIDs.isEmpty {
            excludedRows = excludedUIDs.map { uid in
                let name = devices.first(where: { $0.uid == uid })?.name
                return HUDMicrophoneRow(
                    kind: .reenable(uid: uid),
                    title: name ?? "Not Connected Microphone",
                    state: true, enabled: true)
            }
            rows.append(HUDMicrophoneRow(
                kind: .excludedGroup, title: excludedGroupTitle,
                state: false, enabled: true))
        }
        return Plan(rows: rows, excludedRows: excludedRows)
    }

    /// The device "Exclude …" applies to: the one dictation would open, when it
    /// is connected and not already excluded. Nothing is offered when it is the
    /// only microphone left, because excluding it would leave nothing to open.
    static func excludableDevice(
        devices: [AudioInputDevices.Device],
        chosenUID: String?,
        resolvedUID: String?,
        excluded: Set<String>
    ) -> AudioInputDevices.Device? {
        let available = devices.filter { !excluded.contains($0.uid) }
        guard available.count > 1 else { return nil }
        if let resolvedUID, let match = available.first(where: { $0.uid == resolvedUID }) {
            return match
        }
        if let chosenUID, let match = available.first(where: { $0.uid == chosenUID }) {
            return match
        }
        return nil
    }
}

/// The settings change behind Exclude and Allow, as a pure transform so the
/// rule is testable without writing anyone's settings.
enum HUDMicrophoneExclusion {
    struct State: Equatable {
        var chosenUID: String?
        var excludedUIDs: [String]
    }

    static func excluding(_ uid: String, from state: State) -> State {
        guard let uid = MicrophoneSelection.Ladder.identity(uid) else { return state }
        var excluded = state.excludedUIDs
        if !excluded.contains(uid) { excluded.append(uid) }
        // A pick that can no longer be opened is not a preference any more.
        let chosen = state.chosenUID == uid ? nil : state.chosenUID
        return State(chosenUID: chosen, excludedUIDs: excluded)
    }

    static func reenabling(_ uid: String, from state: State) -> State {
        State(
            chosenUID: state.chosenUID,
            excludedUIDs: state.excludedUIDs.filter { $0 != uid })
    }
}
