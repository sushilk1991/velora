// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import ObjectiveC

/// Keeps a harness process off the owner's screen. `--selftest` and
/// `--window-snapshot` build and order in real windows (AppKit gives a
/// window no first responder, sheet or window-server image until it is
/// ordered in), and someone is usually working on this Mac while they run.
///
/// Once installed, for every window in this process:
///
///     order in ──▶ frame moved by `offset`, off every display ──▶ AppKit orders it in
///     setFrame… on a visible window ──▶ same move when the target is over a display
///     constrainFrameRect ──▶ identity (AppKit would pull a titled window back)
///     each run-loop turn ──▶ any visible window over a display is moved and counted
///
/// The move is one fixed translation, so sheets, child windows and popovers
/// keep their place relative to their parent. The app stays `.prohibited`
/// (no Dock icon, no menu bar) and cannot activate itself. A window parked
/// this way is still composited by the window server, so
/// `HeadlessWindows.image(of:)` gets the real render: traffic lights,
/// corners, glass.
///
/// Whole-process and one-way: the method swaps are never undone. Only the
/// harness entry points call `install()`.
enum HeadlessWindows {
    /// Set by the harness's on-screen opt-in (`VELORA_ONSCREEN_SELFTEST=1`,
    /// `--window-snapshot --onscreen`): nothing is installed.
    private(set) static var isInstalled = false
    /// Visible windows the run-loop sweep found over a display: an order-in
    /// or a move that went around the swapped methods. Each is described
    /// here and moved off; a clean run leaves this empty.
    private(set) static var escapes: [String] = []
    /// Self-activations refused.
    private(set) static var refusedActivations = 0

    /// Every display's frame in one rectangle; null with no display.
    static var displays: NSRect {
        NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    }

    /// Whether `frame` shows on any display.
    static func isOverDisplay(_ frame: NSRect) -> Bool {
        !frame.isEmpty && NSScreen.screens.contains { $0.frame.intersects(frame) }
    }

    /// `frame` moved off every display, or unchanged when it is already off.
    static func parked(_ frame: NSRect) -> NSRect {
        guard isOverDisplay(frame) else { return frame }
        let all = displays
        return frame.offsetBy(dx: -(all.width + 20_000), dy: -(all.height + 20_000))
    }

    static func install() {
        guard !isInstalled else { return }
        isInstalled = true

        let app = NSApplication.shared
        swapActivation()
        _ = app.setActivationPolicy(.prohibited)
        swapFrameSetters()
        swapOrdering()

        // The net under the swaps: AppKit has private order-in and frame
        // paths (a sheet, a restored frame), so look once per run-loop turn.
        let sweep = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0
        ) { _, _ in
            HeadlessWindows.sweep()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), sweep, .commonModes)
    }

    /// Moves any visible window that is over a display off it and records
    /// it. Returns the number found.
    @discardableResult
    static func sweep() -> Int {
        guard isInstalled else { return 0 }
        var found = 0
        for window in NSApplication.shared.windows where window.isVisible && isOverDisplay(window.frame) {
            escapes.append("\(type(of: window)) \"\(window.title)\" at \(window.frame)")
            window.setFrameOrigin(window.frame.origin)  // the swapped setter parks it
            found += 1
        }
        return found
    }

    // MARK: - Window-server image

    private typealias WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// The window as the window server composites it, at the backing scale
    /// and without its shadow: what `screencapture -l` saves, but from
    /// inside the process, so it needs no Screen Recording grant and works
    /// on a parked window and behind a locked screen. Nil when the window
    /// is not ordered in or the server has no image for it.
    ///
    /// `CGWindowListCreateImage` is marked unavailable to Swift since the
    /// macOS 15 SDK in favour of ScreenCaptureKit, which needs the grant and
    /// refuses a locked screen (-3811, measured on macOS 27.2); the symbol
    /// itself still ships, so it is looked up at run time.
    static func image(of window: NSWindow) -> CGImage? {
        guard window.isVisible, window.windowNumber > 0,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            return nil
        }

        let capture = unsafeBitCast(symbol, to: WindowImage.self)
        let onlyThisWindow: UInt32 = 1 << 3        // kCGWindowListOptionIncludingWindow
        let options: UInt32 = (1 << 0) | (1 << 3)  // boundsIgnoreFraming | bestResolution
        return capture(.null, onlyThisWindow, UInt32(window.windowNumber), options)?.takeRetainedValue()
    }

    // MARK: - Method swaps

    private static func swap<Block>(
        _ selector: Selector, on owner: AnyClass = NSWindow.self, _ body: (IMP) -> Block
    ) {
        guard let method = class_getInstanceMethod(owner, selector) else {
            fatalError("HeadlessWindows: \(owner) has no \(selector)")
        }

        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(body(original)))
    }

    private static func swapFrameSetters() {
        typealias SetFrame = @convention(c) (NSWindow, Selector, NSRect, Bool) -> Void
        typealias SetFrameAnimated = @convention(c) (NSWindow, Selector, NSRect, Bool, Bool) -> Void
        typealias SetPoint = @convention(c) (NSWindow, Selector, NSPoint) -> Void
        typealias Constrain = @convention(c) (NSWindow, Selector, NSRect, NSScreen?) -> NSRect

        // A hidden window keeps the frame it was given: it is parked when it
        // orders in, and frame maths on a window nobody sees stays exact.
        func target(_ window: NSWindow, _ frame: NSRect) -> NSRect {
            window.isVisible ? parked(frame) : frame
        }

        let setFrame = #selector(NSWindow.setFrame(_:display:))
        swap(setFrame) { original -> @convention(block) (NSWindow, NSRect, Bool) -> Void in
            let call = unsafeBitCast(original, to: SetFrame.self)
            return { window, frame, display in call(window, setFrame, target(window, frame), display) }
        }
        let setFrameAnimated = #selector(NSWindow.setFrame(_:display:animate:))
        swap(setFrameAnimated) { original -> @convention(block) (NSWindow, NSRect, Bool, Bool) -> Void in
            let call = unsafeBitCast(original, to: SetFrameAnimated.self)
            return { window, frame, display, animate in
                call(window, setFrameAnimated, target(window, frame), display, animate)
            }
        }
        let setOrigin = #selector(NSWindow.setFrameOrigin(_:))
        swap(setOrigin) { original -> @convention(block) (NSWindow, NSPoint) -> Void in
            let call = unsafeBitCast(original, to: SetPoint.self)
            return { window, origin in
                call(window, setOrigin, target(window, NSRect(origin: origin, size: window.frame.size)).origin)
            }
        }
        let setTopLeft = #selector(NSWindow.setFrameTopLeftPoint(_:))
        swap(setTopLeft) { original -> @convention(block) (NSWindow, NSPoint) -> Void in
            let call = unsafeBitCast(original, to: SetPoint.self)
            return { window, point in
                let size = window.frame.size
                let moved = target(window, NSRect(
                    x: point.x, y: point.y - size.height, width: size.width, height: size.height))
                call(window, setTopLeft, NSPoint(x: moved.minX, y: moved.maxY))
            }
        }
        // AppKit constrains a titled window to its screen as it orders in,
        // which would bring a parked one straight back.
        let constrain = #selector(NSWindow.constrainFrameRect(_:to:))
        swap(constrain) { original -> @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect in
            let call = unsafeBitCast(original, to: Constrain.self)
            return { window, frame, screen in
                isOverDisplay(frame) ? call(window, constrain, frame, screen) : frame
            }
        }
    }

    private static func swapOrdering() {
        typealias Order = @convention(c) (NSWindow, Selector, Any?) -> Void
        typealias OrderPlain = @convention(c) (NSWindow, Selector) -> Void
        typealias OrderRelative = @convention(c) (NSWindow, Selector, NSWindow.OrderingMode, Int) -> Void

        // Parks a hidden window before AppKit orders it in. The frame swap
        // leaves hidden windows alone, so this goes to the original setter.
        let setOrigin = #selector(NSWindow.setFrameOrigin(_:))
        typealias SetPoint = @convention(c) (NSWindow, Selector, NSPoint) -> Void
        let moveTo = unsafeBitCast(
            class_getMethodImplementation(NSWindow.self, setOrigin)!, to: SetPoint.self)
        func park(_ window: NSWindow) {
            let frame = window.frame
            let off = parked(frame)
            if off != frame {
                // Hidden here, so the swapped setter passes the origin through.
                moveTo(window, setOrigin, off.origin)
            }
        }

        for selector in [
            #selector(NSWindow.orderFront(_:)), #selector(NSWindow.orderBack(_:)),
            #selector(NSWindow.makeKeyAndOrderFront(_:)),
        ] {
            swap(selector) { original -> @convention(block) (NSWindow, Any?) -> Void in
                let call = unsafeBitCast(original, to: Order.self)
                return { window, sender in
                    park(window)
                    call(window, selector, sender)
                }
            }
        }
        let regardless = #selector(NSWindow.orderFrontRegardless)
        swap(regardless) { original -> @convention(block) (NSWindow) -> Void in
            let call = unsafeBitCast(original, to: OrderPlain.self)
            return { window in
                park(window)
                call(window, regardless)
            }
        }
        let relative = #selector(NSWindow.order(_:relativeTo:))
        swap(relative) { original -> @convention(block) (NSWindow, NSWindow.OrderingMode, Int) -> Void in
            let call = unsafeBitCast(original, to: OrderRelative.self)
            return { window, place, other in
                if place != .out {
                    park(window)
                }
                call(window, relative, place, other)
            }
        }
    }

    /// The harness never becomes a regular app and never takes focus, even
    /// when the production code it drives asks (`presentShell`, alerts).
    private static func swapActivation() {
        typealias SetPolicy = @convention(c) (NSApplication, Selector, NSApplication.ActivationPolicy) -> Bool
        let setPolicy = #selector(NSApplication.setActivationPolicy(_:))
        swap(setPolicy, on: NSApplication.self) {
            original -> @convention(block) (NSApplication, NSApplication.ActivationPolicy) -> Bool in
            let call = unsafeBitCast(original, to: SetPolicy.self)
            return { app, _ in call(app, setPolicy, .prohibited) }
        }
        swap(#selector(NSApplication.activate(ignoringOtherApps:)), on: NSApplication.self) {
            _ -> @convention(block) (NSApplication, Bool) -> Void in
            { _, _ in refusedActivations += 1 }
        }
        swap(#selector(NSApplication.activate as (NSApplication) -> () -> Void), on: NSApplication.self) {
            _ -> @convention(block) (NSApplication) -> Void in
            { _ in refusedActivations += 1 }
        }
    }
}
#endif
