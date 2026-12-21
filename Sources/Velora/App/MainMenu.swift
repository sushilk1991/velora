import AppKit

/// Ref-counted activation policy. While any real window (Settings,
/// onboarding) is open on the active Desktop Space — or Velora is active —
/// the app runs as a REGULAR app so "Velora / File / Edit…" appear in the
/// menu bar and a Dock icon sits under the window. When the user switches to
/// a native full-screen app Space (or a Space without a visible Velora
/// window, or minimizes every Velora window while inactive), Velora drops
/// back to `.accessory` so its menubar dropdown and floating HUD context menu
/// continue to render over full-screen apps instead of being suppressed by
/// macOS. When the last window closes, the policy returns to `.accessory`.
enum AppActivation {
    private final class WeakWindow {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    private static var holds = 0
    private static var trackedWindows: [ObjectIdentifier: WeakWindow] = [:]
    private static var observersInstalled = false
    private static var appObservers: [NSObjectProtocol] = []
    private static var workspaceObservers: [NSObjectProtocol] = []

    /// Pure decision rule for the effective activation policy; exposed for Selftest.
    static func desiredPolicy(
        holds: Int,
        appIsActive: Bool,
        hasUntrackedHold: Bool,
        hasVisibleRegularWindowOnActiveSpace: Bool,
        frontmostAppIsFullScreen: Bool
    ) -> NSApplication.ActivationPolicy {
        guard holds > 0 else { return .accessory }
        if appIsActive || hasUntrackedHold { return .regular }
        if frontmostAppIsFullScreen { return .accessory }
        return hasVisibleRegularWindowOnActiveSpace ? .regular : .accessory
    }

    /// True when a frontmost layer-0 window covers an entire screen (native
    /// macOS full-screen Space, including on a secondary monitor when
    /// "Displays have separate Spaces" is enabled).
    static func windowCoversFullScreen(
        windowSize: CGSize,
        screenSizes: [CGSize]
    ) -> Bool {
        screenSizes.contains { screen in
            screen.width > 0 && screen.height > 0
                && abs(windowSize.width - screen.width) <= 2
                && abs(windowSize.height - screen.height) <= 2
        }
    }

    /// Installs Space, app-activation, and window-minimization observers so
    /// switching into a full-screen app drops Velora to `.accessory` even while
    /// a shell window remains open on Desktop. Call once on launch.
    static func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let defaultCenter = NotificationCenter.default
        for name in [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ] {
            appObservers.append(defaultCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { _ in
                syncPolicy()
            })
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didActivateApplicationNotification,
        ] {
            workspaceObservers.append(workspaceCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { _ in
                syncPolicy()
            })
        }
    }

    static func acquireRegular(for window: NSWindow? = nil) {
        holds += 1
        if let window {
            trackedWindows[ObjectIdentifier(window)] = WeakWindow(window)
        }
        apply(.regular)
    }

    /// Re-asserts `.regular` before explicitly bringing an already-open window
    /// forward (e.g. clicking "Open Velora" from a full-screen Space where
    /// Velora had temporarily dropped to `.accessory`).
    static func ensureRegular() {
        guard holds > 0 else { return }
        apply(.regular)
    }

    static func releaseRegular(for window: NSWindow? = nil) {
        if let window {
            trackedWindows.removeValue(forKey: ObjectIdentifier(window))
        }
        holds = max(0, holds - 1)
        if holds == 0 {
            trackedWindows.removeAll()
            apply(.accessory)
        } else {
            syncPolicy()
        }
    }

    static func syncPolicy() {
        pruneReleasedWindows()
        let isActive = NSApp.isActive
        let hasUntrackedHold = holds > trackedWindows.count
        let hasVisibleWindowHere = trackedWindows.values.contains { entry in
            guard let window = entry.window else { return false }
            return window.isVisible && !window.isMiniaturized && window.isOnActiveSpace
        }
        let frontFullScreen = !isActive && isForeignFrontmostAppFullScreen()
        let desired = desiredPolicy(
            holds: holds,
            appIsActive: isActive,
            hasUntrackedHold: hasUntrackedHold,
            hasVisibleRegularWindowOnActiveSpace: hasVisibleWindowHere,
            frontmostAppIsFullScreen: frontFullScreen)
        apply(desired)
    }

    private static func pruneReleasedWindows() {
        trackedWindows = trackedWindows.filter { $0.value.window != nil }
    }

    static func isForeignFrontmostAppFullScreen() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard front.processIdentifier != ownPID else { return false }
        let screenSizes = NSScreen.screens.map(\.frame.size)
        guard !screenSizes.isEmpty,
              let list = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
              ) as? [[String: Any]]
        else { return false }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == front.processIdentifier,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            if windowCoversFullScreen(windowSize: bounds.size, screenSizes: screenSizes) {
                return true
            }
        }
        return false
    }

    private static func apply(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
    }
}

/// The app's main menu. A menubar-accessory app has none by default, so
/// beyond the missing app menus the standard Edit shortcuts (⌘C/⌘V/⌘A/⌘Z)
/// had no menu items to resolve against in Settings text fields. Built once
/// at launch; the menu bar shows it whenever the app is active as a regular
/// app. Every toolbar-ish control in the app keeps a menu counterpart here
/// (HIG: menus are the authoritative command surface).
enum MainMenu {
    /// `target` is the AppDelegate providing the @objc actions; standard
    /// selectors (close, copy, minimize…) stay nil-targeted so the responder
    /// chain resolves them. `hotkeys` are the global ones in force, whose
    /// ⌘1…⌘5 the View menu leaves out (`setPaneKeys`).
    static func install(target: AnyObject, hotkeys: [Hotkey]) {
        // Velora's windows never tab. Left on, AppKit adds Show Tab Bar and
        // Show All Tabs to the View menu and tab items to Window (probed).
        NSWindow.allowsAutomaticWindowTabbing = false

        let main = NSMenu()

        // App menu (title is replaced by the process name at display time).
        let appMenu = NSMenu(title: "Velora")
        appMenu.addItem(item("About Velora", #selector(AppDelegate.menuOpenAbout), target: target))
        appMenu.addItem(.separator())
        appMenu.addItem(item(
            "Settings…", #selector(AppDelegate.menuOpenSettings), target: target, key: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Hide Velora", #selector(NSApplication.hide(_:)), key: "h"))
        appMenu.addItem(item(
            "Hide Others", #selector(NSApplication.hideOtherApplications(_:)),
            key: "h", modifiers: [.command, .option]))
        appMenu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Quit Velora", #selector(NSApplication.terminate(_:)), key: "q"))
        main.addItem(submenuItem(appMenu))

        let fileMenu = NSMenu(title: "File")
        // ⌘O — the real key equivalent behind the menubar's display-only one.
        fileMenu.addItem(item(
            "Open Velora", #selector(AppDelegate.menuOpenMain), target: target, key: "o"))
        fileMenu.addItem(item("Close", #selector(NSWindow.performClose(_:)), key: "w"))
        main.addItem(submenuItem(fileMenu))

        // Standard first-responder editing commands — these are what make the
        // system shortcuts work inside every text field the app hosts.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(item("Undo", Selector(("undo:")), key: "z"))
        editMenu.addItem(item("Redo", Selector(("redo:")), key: "z", modifiers: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(item("Cut", #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(item("Copy", #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(item("Paste", #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(item("Delete", #selector(NSText.delete(_:))))
        editMenu.addItem(item("Select All", #selector(NSText.selectAll(_:)), key: "a"))
        main.addItem(submenuItem(editMenu))

        let view = viewMenu(target: target)
        setPaneKeys(in: view, takenBy: hotkeys)
        main.addItem(submenuItem(view))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windowMenu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        windowMenu.addItem(.separator())
        windowMenu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        main.addItem(submenuItem(windowMenu))

        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item("Velora Website", #selector(AppDelegate.menuOpenWebsite), target: target))
        helpMenu.addItem(item("Velora on GitHub", #selector(AppDelegate.menuOpenGitHub), target: target))
        helpMenu.addItem(item("Star Velora on GitHub", #selector(AppDelegate.menuStarOnGitHub), target: target))
        helpMenu.addItem(item("Report an Issue…", #selector(AppDelegate.menuReportIssue), target: target))
        helpMenu.addItem(.separator())
        helpMenu.addItem(item("Email Support…", #selector(AppDelegate.menuEmailSupport), target: target))
        helpMenu.addItem(.separator())
        // Setup lives here and in Settings › Advanced › Tools now that the
        // menubar menu no longer carries it.
        helpMenu.addItem(item(
            "Setup Assistant…", #selector(AppDelegate.menuOpenSetupAssistant), target: target))
        main.addItem(submenuItem(helpMenu))

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }

    /// The View menu's title; `refreshPaneKeys` finds the menu by it.
    private static let viewTitle = "View"

    /// View › one item per content sidebar pane, in sidebar order, on ⌘1…⌘5.
    /// Settings stays on ⌘, in the App menu. Each item carries its `MainPane`
    /// for `menuShowPane(_:)`. Internal so the selftest can pin the order.
    static func viewMenu(target: AnyObject) -> NSMenu {
        let menu = NSMenu(title: viewTitle)
        for (index, pane) in MainPane.contentPanes.enumerated() {
            let paneItem = item(
                pane.title, #selector(AppDelegate.menuShowPane(_:)),
                target: target, key: String(index + 1))
            paneItem.representedObject = pane
            menu.addItem(paneItem)
        }
        return menu
    }

    /// Re-derives the installed View menu's ⌘1…⌘5 after a hotkey change.
    static func refreshPaneKeys(hotkeys: [Hotkey]) {
        guard let view = NSApp.mainMenu?.item(withTitle: viewTitle)?.submenu else {
            return
        }
        setPaneKeys(in: view, takenBy: hotkeys)
    }

    /// Gives each pane item its ⌘N unless a global hotkey takes that chord.
    /// The hotkey tap consumes it in every app, so the menu would show a
    /// shortcut that never arrives (a 0.25.0 user may have ⌘3 saved).
    /// Items without a pane (AppKit's Enter Full Screen) keep their keys.
    ///
    ///     hotkeys [⌘3]  →  Modes ⌘1  History ⌘2  Stats —  Dictionary ⌘4  Meetings ⌘5
    private static func setPaneKeys(in menu: NSMenu, takenBy hotkeys: [Hotkey]) {
        let taken = Set(hotkeys.compactMap(\.paneDigit))
        for item in menu.items {
            guard let pane = item.representedObject as? MainPane,
                  let index = MainPane.contentPanes.firstIndex(of: pane) else { continue }
            let digit = index + 1
            let isTaken = taken.contains(digit)
            item.keyEquivalent = isTaken ? "" : String(digit)
            item.keyEquivalentModifierMask = isTaken ? [] : [.command]
        }
    }

    private static func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        // The parent item needs its own title — assigning a submenu does not
        // copy it up, and the bar would read "NSMenuItem" (review finding,
        // AppKit-probed).
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(
        _ title: String, _ action: Selector, target: AnyObject? = nil,
        key: String = "", modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = target
        return item
    }
}
