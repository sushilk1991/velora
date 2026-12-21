// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import AVFoundation
import Foundation
import SwiftUI

/// The pill and the mode keys: which mode a dictation gets, whether the pill
/// holds everything it shows, the keys that switch modes only while the
/// dictation key is held, per-mode shortcuts, the rule offer, the Retry
/// replace rules, the context a mode reads, and the order of the release cue.
extension Selftest {

    // MARK: - Suite entry point

    static func testHUDMode() {
        testModeResolution()
        testModeRuleStoreReload()
        testModeSwitchOrderAndKeys()
        testPillGeometryFitsEveryState()
        testStripAndChipRects()
        testModeSwitchKeysAreHeldOnly()
        testModeShortcuts()
        testRuleOfferLedger()
        testRuleWriter()
        testRetryReplaceVerdict()
        testRetryNeverReplacesAnotherOccurrence()
        testModeAutoSendFollowsTheFinalMode()
        testContextCapturePolicy()
        testClipboardFreshnessIgnoresOwnWrites()
        testCapsuleEdgesAreClean()
        testHUDTakesNoKeysAfterADictation()
        testRetryIsHoverAndClickOnly()
        testStaleLatchesNeverEatKeys()
        testReleaseCueOrder()
    }

    // MARK: - Fixtures

    private static func choices() -> [ModeChoice] {
        [
            ModeChoice(name: "Default"),
            ModeChoice(name: "Message", symbol: "bubble.left"),
            ModeChoice(name: "Email", symbol: "envelope"),
            ModeChoice(name: "Note", symbol: "note.text"),
            ModeChoice(name: "Code", symbol: "chevron.left.forwardslash.chevron.right"),
            ModeChoice(name: "Terminal", symbol: "terminal"),
            // The engine test's three rules.
            ModeChoice(name: "Pulls", sites: ["github.com/pulls"]),
            ModeChoice(name: "Hub", sites: ["github.com"]),
            ModeChoice(name: "Browser", apps: ["com.google.Chrome"]),
        ]
    }

    private static func scratchDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("velora-hudmode-\(label)-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Which mode a dictation gets

    /// Mirrors engine/tests/test_modes_v2.py
    /// ::test_the_most_specific_site_rule_wins_and_sites_beat_apps.
    private static func testModeResolution() {
        let modes = choices()
        func name(
            _ url: String?, bundle: String? = "com.google.Chrome", explicit: String? = nil
        ) -> String? {
            ModeRules.resolve(
                modes: modes, bundleID: bundle,
                siteSlug: ScreenContext.siteSlug(forHost: url.flatMap { URL(string: $0)?.host }),
                url: url, explicit: explicit)?.mode.name
        }
        expect(name("https://github.com/pulls/review-requested") == "Pulls",
               "the most specific website rule wins")
        expect(name("https://github.com/sushil/repo") == "Hub",
               "a shorter website rule still beats an app rule")
        expect(name("https://example.com") == "Browser",
               "a page no website rule names falls to the app rule")
        expect(name("https://github.com/pulls", explicit: "Note") == "Note",
               "an explicit pick beats every rule")
        expect(name("https://github.com/pulls", explicit: "No Such Mode") == "Pulls",
               "a pick that names no mode is ignored")
        expect(name(nil, bundle: "com.tinyspeck.slackmacgap") == "Message",
               "a chat app falls back to Message")
        expect(name(nil, bundle: "com.apple.mail") == "Email",
               "a mail app falls back to Email")
        expect(name(nil, bundle: "com.example.unknown") == "Default",
               "an app nobody claims gets Default")
        expect(name(nil, bundle: nil) == "Default", "no app gets Default")
        let source = ModeRules.resolve(
            modes: modes, bundleID: "com.google.Chrome", url: "https://github.com/pulls/1")
        expect(source?.source == .site && source?.siteRule == "github.com/pulls",
               "the resolution names the website rule that chose the mode")
        expect(ModeRules.resolve(modes: [], bundleID: "x") == nil,
               "no modes resolve to nothing, and the chip falls back to its old words")
        expect(ModeRules.siteDisplayName(url: "https://www.github.com/pulls", slug: nil) == "github.com",
               "the site name drops www")
    }

    private static func writeMode(_ directory: URL, _ stem: String, _ fields: [String: Any]) {
        var fields = fields
        if fields["name"] == nil { fields["name"] = stem.capitalized }
        try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("\(stem).json"))
    }

    private static func testModeRuleStoreReload() {
        let directory = scratchDirectory("store")
        defer { try? FileManager.default.removeItem(at: directory) }
        writeMode(directory, "default", ["name": "Default"])
        writeMode(directory, "pulls", ["name": "Pulls", "sites": ["github.com/pulls"], "shortcut": "ctrl+key18"])
        writeMode(directory, "browser", ["name": "Browser", "apps": ["com.google.Chrome"]])
        let center = NotificationCenter()
        let store = ModeRuleStore(directory: directory, observing: center)
        expect(store.resolve(bundleID: "com.google.Chrome", url: "https://github.com/pulls")?.mode.name == "Pulls",
               "the store resolves from the mode files")
        expect(store.shortcutHotkeys.map(\.mode) == ["Pulls"]
               && store.shortcutHotkeys.first?.hotkey.keyCode == 18,
               "the store reads each mode's shortcut")
        writeMode(directory, "hub", ["name": "Hub", "sites": ["github.com"]])
        expect(store.choice(named: "Hub") == nil, "the store is a cache until told to reload")
        center.post(name: .veloraModesChanged, object: nil)
        expect(store.choice(named: "hub")?.name == "Hub",
               "the store reloads when the modes change")
        expect(store.switchOrder.first?.name == "Default",
               "Default comes first in the switch order")
    }

    private static func testModeSwitchOrderAndKeys() {
        let order = ModeRules.switchOrder(choices().reversed())
        expect(order.first?.name == "Default" && order.count == choices().count,
               "Default leads the order whatever the list order was")
        let list = choices()
        expect(ModeSwitchKeys.target(for: .tab(reverse: false), order: list, current: "Default")?.name == "Message",
               "Tab moves to the next mode")
        expect(ModeSwitchKeys.target(for: .tab(reverse: true), order: list, current: "Default")?.name == "Browser",
               "Shift-Tab wraps to the last mode")
        expect(ModeSwitchKeys.target(for: .tab(reverse: false), order: list, current: "Browser")?.name == "Default",
               "Tab wraps to the first mode")
        expect(ModeSwitchKeys.target(for: .tab(reverse: false), order: list, current: nil)?.name == "Default",
               "Tab with nothing chosen starts at the top")
        expect(ModeSwitchKeys.target(for: .digit(4), order: list, current: "Default")?.name == "Note",
               "a digit jumps to that place")
        expect(ModeSwitchKeys.target(for: .digit(9), order: list, current: nil)?.name == "Browser"
               && ModeSwitchKeys.target(for: .digit(10 - 0), order: list, current: nil) == nil,
               "a digit past the end of the list does nothing")
        let strip = HUDModeStrip(kind: .choose, modes: list, selectedName: "Note")
        expect(strip.items.first { $0.name == "Note" }?.digit == 4
               && strip.selectedID == "note" && strip.title == nil,
               "the strip numbers its chips the way the digits count")
        expect(HUDModeStrip(kind: .retry, modes: list, selectedName: nil).title == "Retry in…",
               "the Retry strip is titled")
    }

    // MARK: - Geometry

    /// Every state the pill can be in holds everything it draws: the content
    /// is never wider than its capsule, and no capsule is wider than the panel.
    private static func testPillGeometryFitsEveryState() {
        let icon = NSImage(size: NSSize(width: 32, height: 32))
        let panelInner = HUDPanel.panelSize.width - HUDGeometry.panelEdgePadding * 2
        let names = [
            "Note", "Default",
            "A very long custom mode name that no pill could ever hold",
            "Terminal · English", "Model fallback",
        ]
        let sites = [nil, "github.com", "a-remarkably-long-subdomain.example-company.co.uk"]
        let tiers: [HUDGeometry.TimerTier] = [.minutes, .hours, .tensOfHours]
        var cases = 0
        for name in names {
            for site in sites {
                for switchable in [false, true] {
                    for hasIcon in [false, true] {
                        let context = HUDSessionContext(
                            appIcon: hasIcon ? icon : nil, appID: "com.example.app", modeName: name,
                            siteName: site, switchable: switchable)
                        let chip = HUDGeometry.chipWidth(for: context)
                        expect(chip <= HUDGeometry.maximumChipWidth + 0.01,
                               "the chip stops at its limit for \(name)")
                        for tier in tiers {
                            for state in [HUDState.listening, .transcribing] {
                                let size = HUDView.capsuleMetrics(
                                    for: state, context: context, timer: tier).size
                                let content = HUDGeometry.recordingContentWidth(
                                    chipWidth: chip, timer: tier)
                                cases += 1
                                expect(content <= size.width + 0.01,
                                       "content \(content) fits capsule \(size.width) (\(name), \(String(describing: site)), \(tier))")
                                expect(size.width <= panelInner + 0.01,
                                       "capsule \(size.width) fits the panel (\(name), \(tier))")
                            }
                        }
                        let live = HUDSessionContext(
                            appIcon: hasIcon ? icon : nil, appID: "x", modeName: name,
                            siteName: site, livePreview: true, switchable: switchable)
                        let card = HUDView.capsuleMetrics(for: .listening, context: live).size
                        let liveChip = HUDGeometry.chipWidth(for: live, limit: HUDGeometry.liveChipLimit)
                        cases += 1
                        expect(liveChip <= HUDGeometry.liveChipLimit + 0.01,
                               "the live card's chip stops at its limit for \(name)")
                        expect(HUDGeometry.liveChipOriginX + liveChip + HUDGeometry.liveChipPadding * 2
                                <= card.width,
                               "the live card's footer holds the chip for \(name)")
                        expect(card.width <= panelInner + 0.01 && card.height <= HUDPanel.panelSize.height,
                               "the live card fits the panel")
                    }
                }
            }
        }
        expect(cases > 100, "the geometry sweep ran (\(cases) cases)")

        // The timer's width follows its text. The pill is never narrower for a
        // longer timer, and it grows when the timer is what the row is made of.
        let plain = HUDSessionContext(
            appIcon: icon, modeName: "Terminal · English", siteName: "github.com", switchable: true)
        let m = HUDView.capsuleMetrics(for: .listening, context: plain, timer: .minutes).size.width
        let h = HUDView.capsuleMetrics(for: .listening, context: plain, timer: .hours).size.width
        let t = HUDView.capsuleMetrics(for: .listening, context: plain, timer: .tensOfHours).size.width
        expect(m <= h && h <= t, "a longer timer never narrows the capsule")
        expect(HUDGeometry.recordingTimerWidth(.minutes) < HUDGeometry.recordingTimerWidth(.hours)
               && HUDGeometry.recordingTimerWidth(.hours) < HUDGeometry.recordingTimerWidth(.tensOfHours),
               "each timer tier reserves more width for its digits")
        expect(HUDGeometry.TimerTier(seconds: 3_599) == .minutes
               && HUDGeometry.TimerTier(seconds: 3_600) == .hours
               && HUDGeometry.TimerTier(seconds: 36_000) == .tensOfHours,
               "the timer tiers change at the hour and at ten hours")

        // Idle pill with the pointer over it.
        for name in names {
            for site in sites {
                let context = HUDSessionContext(
                    appIcon: icon, appID: "x", modeName: name, siteName: site, switchable: true)
                let size = HUDView.capsuleMetrics(for: .standby, context: nil, standby: context).size
                let content = HUDGeometry.standbyInset * 2 + HUDGeometry.standbyChipWidth(context)
                    + VeloraSpacing.s + HUDGeometry.standbyGlyphWidth
                expect(content <= size.width + 0.01 && size.width <= panelInner + 0.01,
                       "the widened idle pill holds its chip for \(name)")
                expect(HUDGeometry.standbyChipWidth(context)
                        <= HUDGeometry.standbyChipLimit + HUDGeometry.chipChevronGap + 0.01,
                       "the idle chip stops at its limit for \(name)")
            }
        }

        // The rule offer and every other capsule stay inside the panel too.
        let offer = HUDView.capsuleMetrics(
            for: .ruleOffer(mode: "A very long custom mode name", appName: "An App With A Rather Long Name", bundleID: "x"),
            context: nil).size
        expect(offer.width <= panelInner + 0.01,
               "the rule offer fits the panel with long names")
        for state in [HUDState.inserted, .error("x"), .notice(symbol: "x", message: String(repeating: "word ", count: 40)),
                      .meeting(title: "t", systemAudio: true)] {
            let size = HUDView.capsuleMetrics(for: state, context: nil).size
            expect(size.width <= panelInner + 0.01, "\(state) fits the panel")
        }
        expect(HUDPanel.panelSize.height >= HUDGeometry.liveCardHeight / 2
               + HUDPanel.panelSize.height / 2 + HUDGeometry.stripGap + HUDGeometry.stripHeight,
               "the strip fits above the tallest live card inside the panel")
    }

    private static func testStripAndChipRects() {
        let panel = NSRect(origin: .zero, size: HUDPanel.panelSize)
        let icon = NSImage(size: NSSize(width: 32, height: 32))
        let many = (1...14).map { ModeChoice(name: "A mode called number \($0) with a long name") }
        let sets: [[ModeChoice]] = [Array(choices().prefix(3)), choices(), many]
        for modes in sets {
            for kind in [HUDModeStrip.Kind.choose, .retry] {
                let strip = HUDModeStrip(kind: kind, modes: modes, selectedName: nil)
                let width = HUDGeometry.stripWidth(strip)
                expect(width <= HUDGeometry.stripMaxWidth + 0.01
                       && HUDGeometry.stripMaxWidth <= HUDPanel.panelSize.width,
                       "the strip never outgrows the panel (\(modes.count) modes)")
                if modes.count <= 6 {
                    expect(abs(width - HUDGeometry.stripContentWidth(strip)) < 0.01,
                           "a short strip shows every mode with no scrolling")
                }
                // Whole chips only: the visible run fits its room, holds the
                // selection, and every chip beyond it is simply not shown.
                let anchors = modes.map { Optional($0.name) } + [nil]
                for pick in anchors {
                    let paged = HUDModeStrip(kind: kind, modes: modes, selectedName: pick)
                    let range = HUDGeometry.stripVisibleRange(paged)
                    if !HUDGeometry.stripOverflows(paged) {
                        expect(range == paged.items.indices, "a row that fits shows every mode")
                        continue
                    }
                    let widths = paged.items[range].map(HUDGeometry.stripItemWidth)
                    let used = widths.reduce(0, +) + HUDGeometry.stripItemGap * CGFloat(widths.count - 1)
                    expect(!range.isEmpty && used <= HUDGeometry.stripChipsRoom(paged) + 0.01,
                           "the visible chips fit beside the title and chevrons (\(modes.count) modes, \(pick ?? "none"))")
                    let anchor = paged.selectedID.flatMap { id in paged.items.firstIndex { $0.id == id } } ?? 0
                    expect(range.contains(anchor), "the selected chip is visible (\(pick ?? "none"))")
                    let room = HUDGeometry.stripChipsRoom(paged)
                    let more = { (index: Int) in
                        used + HUDGeometry.stripItemGap + HUDGeometry.stripItemWidth(paged.items[index]) <= room
                    }
                    expect(!(range.upperBound < paged.items.count && more(range.upperBound))
                           && !(range.lowerBound > 0 && more(range.lowerBound - 1)),
                           "the run holds as many whole chips as fit (\(pick ?? "none"))")
                    let total = HUDGeometry.stripTitleWidth(paged) + HUDGeometry.stripHintWidth * 2
                        + used + VeloraSpacing.s * 2
                    expect(total <= HUDGeometry.stripWidth(paged) + 0.01,
                           "title, chevrons and chips fit the strip's width")
                }
                for above in [true, false] {
                    for (state, context) in [
                        (HUDState.standby, HUDSessionContext?.none),
                        (.listening, HUDSessionContext(appIcon: icon, modeName: "Note", switchable: true)),
                        (.listening, HUDSessionContext(appIcon: icon, modeName: "Note", livePreview: true, switchable: true)),
                    ] {
                        for edge in [HUDEdge.leading, .center, .trailing] {
                            let rect = HUDPanel.stripHitRect(
                                for: state, edge: edge, context: context, strip: strip, above: above)
                            expect(panel.contains(rect),
                                   "the strip's click region stays in the panel (\(state), \(edge), above \(above))")
                            let hit = HUDPanel.hitRect(for: state, edge: edge, context: context)
                            expect(rect.minY >= hit.maxY - 2 || rect.maxY <= hit.minY + 2
                                   || !(rect.intersects(hit) && rect.intersection(hit).height > 6),
                                   "the strip does not sit on the pill")
                        }
                    }
                }
            }
        }
        for edge in [HUDEdge.leading, .center, .trailing] {
            let context = HUDSessionContext(appIcon: icon, modeName: "Note", switchable: true)
            let chip = HUDPanel.chipHitRect(for: .listening, edge: edge, context: context)
            let hit = HUDPanel.hitRect(for: .listening, edge: edge, context: context)
            expect(!chip.isEmpty && hit.contains(chip), "the chip button lies inside the pill (\(edge))")
            let plain = HUDSessionContext(appIcon: icon, modeName: "Note")
            expect(HUDPanel.chipHitRect(for: .listening, edge: edge, context: plain).isEmpty,
                   "a chip that cannot switch is not a button")
            let live = HUDSessionContext(appIcon: icon, modeName: "Note", livePreview: true, switchable: true)
            let liveChip = HUDPanel.chipHitRect(for: .listening, edge: edge, context: live)
            expect(HUDPanel.hitRect(for: .listening, edge: edge, context: live).contains(liveChip)
                   && !liveChip.isEmpty,
                   "the live card's chip button lies inside the card (\(edge))")
            let idle = HUDSessionContext(appIcon: icon, modeName: "Note", switchable: true)
            let idleChip = HUDPanel.chipHitRect(for: .standby, edge: edge, context: nil, standby: idle)
            expect(!idleChip.isEmpty
                   && HUDPanel.hitRect(for: .standby, edge: edge, context: nil, standby: idle).contains(idleChip),
                   "the widened idle pill's chip button lies inside it")
            expect(HUDPanel.chipHitRect(for: .standby, edge: edge, context: nil).isEmpty,
                   "the small idle pill has no chip button")
        }

        // The rule offer's Yes and No sit inside its pill, and the pill in the panel.
        for (mode, app) in [("Note", "Notes"), ("A very long custom mode name", "An App With A Rather Long Name")] {
            let state = HUDState.ruleOffer(mode: mode, appName: app, bundleID: "x")
            for edge in [HUDEdge.leading, .center, .trailing] {
                guard let answers = HUDPanel.ruleOfferAnswerRects(for: state, edge: edge) else {
                    expect(false, "the rule offer has answer rects"); continue
                }
                let pill = HUDPanel.hitRect(for: state, edge: edge, context: nil)
                expect(panel.contains(pill), "the offer pill sits inside the panel (\(edge))")
                for (name, rect) in [("Yes", answers.yes), ("No", answers.no)] {
                    expect(!rect.isEmpty && pill.contains(rect) && panel.contains(rect),
                           "the \(name) button sits inside the offer pill and the panel (\(edge), \(mode))")
                }
                expect(!answers.yes.intersects(answers.no), "Yes and No do not overlap")
                expect(answers.yes.maxX < answers.no.minX, "Yes sits left of No")
            }
        }
        expect(HUDPanel.ruleOfferAnswerRects(for: .standby, edge: .center) == nil,
               "no other state has offer buttons")

        // The memoized rect follows the strip and the widened pill.
        let cache = HUDHitRectCache()
        let frame = NSRect(x: 0, y: 0, width: 500, height: 240)
        let base = HUDHitRectCache.Key(frame: frame, state: .standby, edge: .center, context: nil)
        var widened = base
        widened.standby = HUDSessionContext(appIcon: icon, modeName: "Note", switchable: true)
        var withStrip = base
        withStrip.strip = HUDModeStrip(kind: .choose, modes: choices(), selectedName: nil)
        var below = withStrip
        below.stripAbove = false
        var later = base
        later.timer = .hours
        for key in [base, widened, withStrip, below, later] {
            _ = cache.rect(for: key) { _ in .zero }
        }
        expect(cache.recomputeCount == 5,
               "the widened pill, the strip, its side and the timer tier each recompute the rect")
    }

    // MARK: - Keys

    private static let tabKey: Int64 = 48
    private static let optionFlag = CGEventFlags.maskAlternate.rawValue

    private static func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private static func testModeSwitchKeysAreHeldOnly() {
        let monitor = HotkeyMonitor()
        let delegate = HotkeySelftestDelegate()
        monitor.delegate = delegate
        monitor.hotkey = .rightOption
        delegate.modeSwitchArmed = true

        expect(!monitor.handleKeyDown(keyCode: tabKey, flags: 0, isRepeat: false),
               "Tab passes through when the dictation key is not held")
        expect(!monitor.handleKeyDown(keyCode: 18, flags: 0, isRepeat: false),
               "a digit passes through when the dictation key is not held")
        expect(!monitor.handleKeyUp(keyCode: tabKey), "…and so does its key-up")

        // Hold the dictation key.
        monitor.handleFlagsChanged(keyCode: 61, flags: optionFlag)
        expect(monitor.handleKeyDown(keyCode: tabKey, flags: optionFlag, isRepeat: false),
               "Tab is consumed while the dictation key is held")
        expect(monitor.handleKeyDown(keyCode: tabKey, flags: optionFlag, isRepeat: true),
               "its autorepeat is consumed")
        expect(monitor.handleKeyUp(keyCode: tabKey), "its key-up is consumed")
        expect(!monitor.handleKeyUp(keyCode: tabKey), "…once")
        expect(monitor.handleKeyDown(
            keyCode: tabKey, flags: optionFlag | CGEventFlags.maskShift.rawValue, isRepeat: false),
               "Shift-Tab is consumed while the dictation key is held")
        _ = monitor.handleKeyUp(keyCode: tabKey)
        expect(monitor.handleKeyDown(keyCode: 20, flags: optionFlag, isRepeat: false),
               "a digit is consumed while the dictation key is held")
        _ = monitor.handleKeyUp(keyCode: 20)
        expect(!monitor.handleKeyDown(
            keyCode: tabKey, flags: optionFlag | CGEventFlags.maskCommand.rawValue, isRepeat: false),
               "Command-Tab is never taken")
        expect(!monitor.handleKeyDown(
            keyCode: 18, flags: optionFlag | CGEventFlags.maskShift.rawValue, isRepeat: false),
               "Shift-1 is a real chord and is never taken")
        expect(!monitor.handleKeyDown(
            keyCode: tabKey, flags: optionFlag, isRepeat: false, comboCanBeSuppressed: false),
               "without a filtering event tap nothing is consumed")
        settle()
        expect(delegate.modeSwitchKeys == [.tab(reverse: false), .tab(reverse: true), .digit(3)],
               "the take hears Tab, Shift-Tab and the digit once each (got \(delegate.modeSwitchKeys))")

        // Not armed (a take that cannot change mode): the keys are the app's.
        delegate.modeSwitchArmed = false
        expect(!monitor.handleKeyDown(keyCode: tabKey, flags: optionFlag, isRepeat: false),
               "Tab passes through when the take cannot change mode")

        // Released: a hands-free recording keeps its Tab for the app.
        delegate.modeSwitchArmed = true
        monitor.handleFlagsChanged(keyCode: 61, flags: 0)
        expect(!monitor.handleKeyDown(keyCode: tabKey, flags: 0, isRepeat: false),
               "Tab passes through in a hands-free recording once the key is let go")
        _ = monitor.handleKeyUp(keyCode: tabKey)

        // A combo dictation key counts as held until its own key-up.
        let combo = HotkeyMonitor()
        let comboDelegate = HotkeySelftestDelegate()
        comboDelegate.modeSwitchArmed = true
        combo.delegate = comboDelegate
        combo.hotkey = Hotkey(
            keyCode: 2, modifiers: CGEventFlags.maskControl.rawValue, isModifierOnly: false)
        let control = CGEventFlags.maskControl.rawValue
        expect(!combo.handleKeyDown(keyCode: tabKey, flags: control, isRepeat: false),
               "Tab passes while a combo hotkey is not held")
        _ = combo.handleKeyUp(keyCode: tabKey)
        expect(combo.handleKeyDown(keyCode: 2, flags: control, isRepeat: false),
               "the combo hotkey itself still starts dictation")
        expect(combo.handleKeyDown(keyCode: tabKey, flags: control, isRepeat: false),
               "Tab is consumed while a combo hotkey is held")
        _ = combo.handleKeyUp(keyCode: tabKey)
        _ = combo.handleKeyUp(keyCode: 2)
        expect(!combo.handleKeyDown(keyCode: tabKey, flags: control, isRepeat: false),
               "Tab passes again once the combo hotkey is released")
    }

    private static func testModeShortcuts() {
        let monitor = HotkeyMonitor()
        let delegate = HotkeySelftestDelegate()
        monitor.delegate = delegate
        monitor.hotkey = .rightOption
        let control = CGEventFlags.maskControl.rawValue
        let shortcut = Hotkey(modeShortcut: "ctrl+key18")!
        monitor.modeShortcuts = [(shortcut, "Note")]

        expect(!monitor.handleKeyDown(keyCode: 18, flags: 0, isRepeat: false),
               "the shortcut's key alone is not the shortcut")
        expect(!monitor.handleKeyDown(
            keyCode: 18, flags: control | CGEventFlags.maskShift.rawValue, isRepeat: false),
               "extra modifiers are not the shortcut")
        expect(monitor.handleKeyDown(keyCode: 18, flags: control, isRepeat: false),
               "a mode's shortcut is consumed")
        expect(monitor.handleKeyDown(keyCode: 18, flags: control, isRepeat: true),
               "its autorepeat is consumed and starts nothing more")
        expect(monitor.isLatchedComboRepeat(keyCode: 18, isRepeat: true),
               "the held shortcut's repeat is not physical input")
        expect(monitor.handleKeyUp(keyCode: 18), "its release is consumed")
        settle()
        expect(delegate.modeShortcutDowns == ["Note"] && delegate.modeShortcutUps == ["Note"],
               "one press is one hold: down once, up once (got \(delegate.modeShortcutDowns), \(delegate.modeShortcutUps))")
        expect(delegate.hotkeyDownCount == 0, "a mode's shortcut is not the main hotkey")

        // Holding it counts as holding the dictation key: Tab switches mode.
        delegate.modeSwitchArmed = true
        _ = monitor.handleKeyDown(keyCode: 18, flags: control, isRepeat: false)
        expect(monitor.handleKeyDown(keyCode: tabKey, flags: control, isRepeat: false),
               "Tab is consumed while a mode's shortcut is held")
        _ = monitor.handleKeyUp(keyCode: tabKey)
        _ = monitor.handleKeyUp(keyCode: 18)
        expect(!monitor.handleKeyDown(keyCode: tabKey, flags: control, isRepeat: false),
               "…and passes once it is let go")
        _ = monitor.handleKeyUp(keyCode: tabKey)

        // A global Velora hotkey wins a conflict.
        let global = HotkeyMonitor()
        let globalDelegate = HotkeySelftestDelegate()
        global.delegate = globalDelegate
        global.hotkey = shortcut
        global.modeShortcuts = [(shortcut, "Note")]
        _ = global.handleKeyDown(keyCode: 18, flags: control, isRepeat: false)
        _ = global.handleKeyUp(keyCode: 18)
        settle()
        expect(globalDelegate.modeShortcutDowns.isEmpty && globalDelegate.hotkeyDownCount == 1,
               "a shortcut equal to the main hotkey is ignored")
        let send = HotkeyMonitor()
        let sendDelegate = HotkeySelftestDelegate()
        send.delegate = sendDelegate
        send.hotkey = .rightOption
        send.secondaryHotkeys = [.edit: shortcut]
        send.modeShortcuts = [(shortcut, "Note")]
        _ = send.handleKeyDown(keyCode: 18, flags: control, isRepeat: false)
        _ = send.handleKeyUp(keyCode: 18)
        settle()
        expect(sendDelegate.modeShortcutDowns.isEmpty && sendDelegate.editHotkeyDownCount == 1,
               "a shortcut equal to another Velora hotkey is ignored")

        // Without a filtering tap a mode's shortcut cannot be consumed.
        let open = HotkeyMonitor()
        let openDelegate = HotkeySelftestDelegate()
        open.delegate = openDelegate
        open.hotkey = .rightOption
        open.modeShortcuts = [(shortcut, "Note")]
        _ = open.handleKeyDown(
            keyCode: 18, flags: control, isRepeat: false, comboCanBeSuppressed: false)
        _ = open.handleKeyUp(keyCode: 18)
        settle()
        expect(openDelegate.modeShortcutDowns.isEmpty,
               "a mode's shortcut fails closed without a filtering tap")

        // Registration.
        expect(Hotkey(modeShortcut: "ctrl+key18") == shortcut
               && shortcut.modeShortcutString == "ctrl+key18"
               && Hotkey(modeShortcut: "nonsense") == nil && Hotkey(modeShortcut: "ctrl") == nil,
               "a shortcut round-trips through its stored text")
    }

    // MARK: - Rule offer

    private static func testRuleOfferLedger() {
        // A domain named by absolute path keeps its plist in a temporary
        // folder, not the owner's Library/Preferences.
        let folder = scratchDirectory("ledger")
        let suite = folder.appendingPathComponent("ruleoffer").path
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let ledger = RuleOfferLedger(defaults: defaults)
        expect(!ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "the first override asks nothing")
        expect(ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "the second override to the same mode in the same app is offered")
        expect(RuleOfferLedger(defaults: defaults).recordOverride(bundleID: "COM.APPLE.MAIL", mode: "note"),
               "the count outlives the ledger and ignores case")
        ledger.recordDeclined(bundleID: "com.apple.mail", mode: "Note")
        expect(ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "one no still allows another offer")
        ledger.recordDeclined(bundleID: "com.apple.mail", mode: "Note")
        expect(!ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "two nos silence the offer")
        expect(!ledger.recordOverride(bundleID: "com.apple.mail", mode: "Email"),
               "choosing a different mode there starts a new count")
        expect(!ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "…and the first mode's count started over with it")
        expect(ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "…so its second override is offered again")
        ledger.recordAccepted(bundleID: "com.apple.mail")
        expect(!ledger.recordOverride(bundleID: "com.apple.mail", mode: "Note"),
               "an accepted rule clears the count")
        expect(!ledger.recordOverride(bundleID: "com.other", mode: "Note"),
               "another app counts on its own")
    }

    private static func testRuleWriter() {
        let directory = scratchDirectory("writer")
        defer { try? FileManager.default.removeItem(at: directory) }
        writeMode(directory, "note", ["name": "Note", "prompt": "Keep it tight.", "apps": ["com.apple.Notes"]])
        writeMode(directory, "email", ["name": "Email", "apps": ["com.apple.mail", "com.other"]])
        writeMode(directory, "default", ["name": "Default"])
        func apps(_ stem: String) -> [String] {
            let data = try! Data(contentsOf: directory.appendingPathComponent("\(stem).json"))
            return ((try! JSONSerialization.jsonObject(with: data)) as! [String: Any])["apps"] as? [String] ?? []
        }
        expect(ModeRuleWriter.assign(bundleID: "com.apple.mail", toMode: "note", in: directory),
               "the rule is written")
        expect(apps("note") == ["com.apple.Notes", "com.apple.mail"],
               "the mode gains the app (got \(apps("note")))")
        expect(apps("email") == ["com.other"], "every other mode loses it (got \(apps("email")))")
        let data = try! Data(contentsOf: directory.appendingPathComponent("note.json"))
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        expect(object["prompt"] as? String == "Keep it tight.",
               "the rest of the mode file is kept")
        expect(ModeRuleWriter.assign(bundleID: "com.apple.mail", toMode: "Note", in: directory)
               && apps("note").filter { $0 == "com.apple.mail" }.count == 1,
               "assigning again adds nothing twice")
        expect(!ModeRuleWriter.assign(bundleID: "com.apple.mail", toMode: "No Such Mode", in: directory),
               "a mode with no file is refused")

        // A file that is not a valid mode is left alone, and so is everything else.
        let before = try! Data(contentsOf: directory.appendingPathComponent("email.json"))
        try! Data("{ not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
        expect(ModeRuleWriter.assign(bundleID: "com.new.app", toMode: "Email", in: directory),
               "a broken neighbour does not block the rule")
        expect(String(data: try! Data(contentsOf: directory.appendingPathComponent("broken.json")), encoding: .utf8)
               == "{ not json", "the broken file is untouched")
        expect(before != (try! Data(contentsOf: directory.appendingPathComponent("email.json"))),
               "the target file did change")
        // A target mode whose file will not validate: nothing at all changes.
        writeMode(directory, "bad", ["name": "Bad", "formatting": "wildly"])
        let noteBefore = try! Data(contentsOf: directory.appendingPathComponent("note.json"))
        expect(!ModeRuleWriter.assign(bundleID: "com.apple.mail", toMode: "Bad", in: directory),
               "a malformed target is refused quietly")
        expect(noteBefore == (try! Data(contentsOf: directory.appendingPathComponent("note.json"))),
               "…and no other file was changed for it")
    }

    // MARK: - Retry

    private static func testRetryReplaceVerdict() {
        // The range is where the text went in, read at insert time.
        func verdict(
            _ value: String?, inserted: String = "hello there", same: Bool = true,
            front: String? = "com.app", target: String? = "com.app", at location: Int? = 0
        ) -> InsertedSpan.Verdict {
            InsertedSpan.verdict(
                targetBundleID: target, frontBundleID: front, sameField: same,
                fieldValue: value, inserted: inserted,
                anchor: location.map { NSRange(location: $0, length: (inserted as NSString).length) })
        }
        expect(verdict("hello there") == .replace(NSRange(location: 0, length: 11)),
               "a field holding exactly the inserted text is replaced")
        expect(verdict("Dear Sam, hello there. Thanks", at: 10) == .replace(NSRange(location: 10, length: 11)),
               "the inserted text is replaced where it went in, inside a longer field")
        expect(verdict("😀 hello there", at: 3) == .replace(NSRange(location: 3, length: 11)),
               "the range counts UTF-16 units")
        expect(verdict("hello there, hello there", at: 13) == .replace(NSRange(location: 13, length: 11)),
               "with the same words twice, only the inserted ones are replaced")
        expect(verdict("hello thre") == .copy(.fieldChanged),
               "text the user has edited is not replaced")
        expect(verdict("") == .copy(.fieldChanged), "an emptied field is not replaced")
        expect(verdict(nil) == .copy(.unreadable), "a field that cannot be read is not replaced")
        expect(verdict("hello there", same: false) == .copy(.focusMoved),
               "another field is not replaced")
        expect(verdict("hello there", front: "com.other") == .copy(.focusMoved),
               "another app is not replaced")
        expect(verdict("hello there", target: nil, ) == .copy(.focusMoved),
               "no target app is not replaced")
        expect(verdict("anything", inserted: "") == .copy(.fieldChanged),
               "nothing inserted means nothing to replace")

        let now = Date()
        let window = RetryWindow(
            session: "s", bundleID: "b", appName: "A", inserted: "x", mode: "Note",
            expires: now.addingTimeInterval(RetryWindow.duration), inputBaseline: 7, element: nil)
        expect(window.isOpen(at: now) && window.isOpen(at: now.addingTimeInterval(4.9))
               && !window.isOpen(at: now.addingTimeInterval(5.1)),
               "the Retry window lasts five seconds")
    }

    /// Codex review, High: Retry searched the whole field for the inserted
    /// words, so deleting them while Retry ran let it overwrite the same
    /// words somewhere else in the document.
    private static func testRetryNeverReplacesAnotherOccurrence() {
        let inserted = "see you at five"
        let length = (inserted as NSString).length
        func verdict(_ value: String, anchor: NSRange?) -> InsertedSpan.Verdict {
            InsertedSpan.verdict(
                targetBundleID: "com.app", frontBundleID: "com.app", sameField: true,
                fieldValue: value, inserted: inserted, anchor: anchor)
        }
        // The document already said it once; the dictation added it at the end.
        let before = "Notes: see you at five. Reply: "
        let after = before + inserted
        let anchor = InsertedSpan.anchor(
            fieldValue: after, caret: NSRange(location: (after as NSString).length, length: 0),
            inserted: inserted)
        expect(anchor == NSRange(location: (before as NSString).length, length: length),
               "the text that ends at the caret is the insertion, not the earlier same words (got \(String(describing: anchor)))")
        expect(verdict(after, anchor: anchor) == .replace(anchor!),
               "untouched, the insertion is replaced where it went in")
        // The user deletes the dictated words while Retry runs.
        expect(verdict(before, anchor: anchor) == .copy(.fieldChanged),
               "after the insertion is deleted, the earlier same words are never replaced")
        // …or types ahead of it, so everything moved.
        expect(verdict("PS. " + after, anchor: anchor) == .copy(.fieldChanged),
               "text that moved is not chased")
        expect(verdict(after, anchor: nil) == .copy(.unanchored),
               "with no recorded place, the field is not searched at all")
        expect(verdict(after, anchor: NSRange(location: 0, length: length + 3)) == .copy(.fieldChanged)
               && verdict(after, anchor: NSRange(location: 400, length: length)) == .copy(.fieldChanged),
               "a range of the wrong size or past the end replaces nothing")

        // Where the insertion is, read at insert time.
        func anchorOf(_ value: String?, caret: Int?, _ text: String = inserted) -> NSRange? {
            InsertedSpan.anchor(
                fieldValue: value, caret: caret.map { NSRange(location: $0, length: 0) }, inserted: text)
        }
        expect(anchorOf("x " + inserted + " ", caret: length + 3) == NSRange(location: 2, length: length),
               "a space typed after the insertion still ends it at the caret")
        expect(anchorOf("x " + inserted, caret: nil) == NSRange(location: 2, length: length),
               "with no caret, a single occurrence is the insertion")
        expect(anchorOf(inserted + " and " + inserted, caret: nil) == nil,
               "with no caret and the words twice, the place is unknown")
        expect(anchorOf(inserted + " and more", caret: (inserted + " and more" as NSString).length)
               == NSRange(location: 0, length: length),
               "a caret that is not at the insertion falls back to the single occurrence")
        expect(anchorOf(inserted + " x " + inserted + " tail", caret: (inserted + " x " + inserted + " tail" as NSString).length) == nil,
               "a caret elsewhere and the words twice: unknown")
        expect(anchorOf(nil, caret: 0) == nil && anchorOf("anything", caret: 0, "") == nil
               && anchorOf("no such words", caret: 3) == nil,
               "an unreadable field, nothing inserted, or text not there: unknown")
    }

    /// Codex review, High: a take started in an auto-send mode and switched
    /// back to the app's own mode still pressed Send.
    private static func testModeAutoSendFollowsTheFinalMode() {
        let modes = [
            ModeChoice(name: "Default"),
            ModeChoice(name: "Chat", autoSend: true),
            ModeChoice(name: "Note"),
        ]
        func choice(_ name: String?) -> ModeChoice? {
            modes.first { $0.name.caseInsensitiveCompare(name ?? "") == .orderedSame }
        }
        var state = ModeSwitchState()
        state.autoMode = "Default"
        expect(state.stopMode == nil, "a take nobody named leaves the mode to the engine")
        expect(state.modeAutoSends(reported: "Chat", choice: choice),
               "an app that resolves to an auto-send mode on its own still sends")
        expect(!state.modeAutoSends(reported: "Note", choice: choice)
               && !state.modeAutoSends(reported: nil, choice: choice)
               && !state.modeAutoSends(reported: "Gone", choice: choice),
               "a mode without auto-send, no mode, or an unknown one never sends")

        // Started in Chat by its shortcut.
        state.override = "Chat"
        state.named = true
        expect(state.stopMode == "Chat" && state.modeAutoSends(reported: "chat", choice: choice),
               "a take that ends in the auto-send mode it was started in sends")
        // Switched back to the app's own mode before stopping.
        state.override = nil
        expect(state.stopMode == "Default",
               "stop names the app's own mode once the take was named, so the engine drops Chat")
        expect(!state.modeAutoSends(reported: "Chat", choice: choice),
               "a final the engine still ran in Chat does not send after switching away")
        expect(!state.modeAutoSends(reported: "Default", choice: choice),
               "…and the mode it ended in does not auto-send")
        // Switched from a plain mode to the auto-send one: that is the final mode.
        state.override = "Chat"
        expect(state.modeAutoSends(reported: "Chat", choice: choice),
               "switching to an auto-send mode sends, as picked")
        state.endTake()
        expect(!state.named && state.stopMode == nil, "the next take starts unnamed")
    }

    // MARK: - Context

    private static func testContextCapturePolicy() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var clock = Date(timeIntervalSince1970: 1_000)
        let watcher = ClipboardChangeWatcher(pasteboard: board, now: { clock })
        let wants = ModeChoice(name: "Reply", contextSelection: true, contextClipboard: true)
        let plain = ModeChoice(name: "Plain")
        let url = URL(string: "https://github.com/pulls")
        var selectionReads = 0
        func capture(_ mode: ModeChoice?) -> DictationContextCapture.Capture {
            DictationContextCapture.capture(
                mode: mode, pageURL: url,
                selection: { selectionReads += 1; return "selected words" },
                watcher: watcher, pasteboard: board)
        }

        board.clearContents()
        board.setString("copied words", forType: .string)
        clock = clock.addingTimeInterval(1)
        var result = capture(wants)
        expect(result.url == "https://github.com/pulls", "the page address is sent")
        expect(result.selection == "selected words" && result.clipboard == nil,
               "a clipboard nobody was watching is not read, even in a mode that asks")
        expect(!watcher.isRunning, "the watcher is off until a mode asks for the clipboard")

        // Watched from now on.
        watcher.setRunning(true)
        defer { watcher.setRunning(false) }
        board.clearContents()
        board.setString("fresh copy", forType: .string)
        watcher.poll()                      // the timer's tick
        clock = clock.addingTimeInterval(2)
        result = capture(wants)
        expect(result.clipboard == "fresh copy", "a clipboard copied 2 s ago is sent")
        expect(result.captured == ["selection", "clipboard"], "the badges follow what was captured")
        clock = clock.addingTimeInterval(1.5)
        result = capture(wants)
        expect(result.clipboard == nil, "a clipboard copied 3.5 s ago is not sent")
        expect(capture(plain).selection == nil && capture(plain).clipboard == nil
               && capture(plain).url != nil,
               "a mode that asks for neither gets neither")
        let before = selectionReads
        _ = capture(plain)
        expect(selectionReads == before, "the selection is not even read for a mode that does not want it")
        expect(capture(nil).selection == nil, "no resolved mode reads nothing")

        // Secrets are never read.
        for type in DictationContextCapture.unreadableTypes {
            board.clearContents()
            board.setString("hunter2", forType: .string)
            board.setString("", forType: NSPasteboard.PasteboardType(type))
            watcher.poll()
            clock = clock.addingTimeInterval(0.5)
            expect(capture(wants).clipboard == nil, "a \(type) item is never sent")
        }
        // Long text is cut, blank text is dropped.
        board.clearContents()
        board.setString(String(repeating: "a", count: 5_000), forType: .string)
        watcher.poll()
        clock = clock.addingTimeInterval(0.5)
        expect(capture(wants).clipboard?.count == 2_000, "the clipboard is cut to 2,000 characters")
        expect(DictationContextCapture.bounded("  \n ") == nil, "blank text is dropped")
        expect(DictationContextCapture.bounded(String(repeating: "b", count: 2_001))?.count == 2_000,
               "the selection is cut to 2,000 characters")
        expect(DictationContextCapture.Capture(url: "u", selection: nil, clipboard: "c").payload
               == ["url": "u", "clipboard": "c"], "only what exists goes on the wire")

        // The watcher reads no text: a count change is all it sees.
        watcher.setRunning(false)
        expect(!watcher.changed(within: 3) && watcher.changedAt == nil,
               "a stopped watcher forgets the last change")
    }

    // MARK: - Capsule silhouette

    /// Renders one HUD state offscreen and returns the worst "kink" at each
    /// end of its pill (or its strip): along every row where the curve has
    /// turned away from the end, the pixel columns that lie outside the shape
    /// must fall off smoothly into the shadow. A stray 1 px line shows as a
    /// large second difference against its neighbours.
    private static func edgeKinks(
        dark: Bool, strip: Bool, configure: (HUDModel) -> Void
    ) -> (left: Double, right: Double)? {
        let model = HUDModel()
        model.edge = .center
        configure(model)
        let size = HUDPanel.panelSize
        let background = dark ? Color(red: 0.10, green: 0.11, blue: 0.13) : Color(red: 0.95, green: 0.94, blue: 0.91)
        let view = NSHostingView(rootView: ZStack {
            background
            HUDView(model: model)
        }.environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isOpaque = false
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = Double(rep.pixelsWide) / Double(size.width)

        let standby = model.pointerOverStandby ? model.standbyContext : nil
        let capsule = HUDView.capsuleMetrics(
            for: model.state, context: model.sessionContext, standby: standby,
            timer: model.timerTier).size
        var width = Double(capsule.width)
        var radius = min(Double(capsule.height) / 2, Double(HUDGeometry.cornerRadius))
        var midFromTop = Double(size.height) / 2
        if strip, let open = model.strip {
            width = Double(HUDGeometry.stripWidth(open))
            radius = Double(HUDGeometry.stripHeight) / 2
            // The strip sits above the pill: panel coordinates grow upward.
            let rect = HUDPanel.stripHitRect(
                for: model.state, edge: .center, context: model.sessionContext,
                standby: standby, strip: open, above: model.stripAbove)
            midFromTop = Double(size.height) - (Double(rect.maxY) - Double(HUDGeometry.stripHeight) / 2)
        }
        let minX = (Double(size.width) - width) / 2
        let leftExtreme = minX * scale
        let rightExtreme = (minX + width) * scale

        func brightness(_ x: Int, _ y: Int) -> Double {
            guard x >= 0, x < rep.pixelsWide, y >= 0, y < rep.pixelsHigh else { return .nan }
            let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            return Double(color?.brightnessComponent ?? 0) * 255
        }
        var worst = (left: 0.0, right: 0.0)
        for sign in [-1.0, 1.0] {
            var dy = 0.3 * radius
            while dy <= 0.9 * radius {
                defer { dy += 0.5 }
                let y = Int((midFromTop + sign * dy) * scale)
                // How far the curve has drawn back from the end on this row.
                let inset = (radius - (radius * radius - dy * dy).squareRoot()) * scale
                // Left: columns up to the extreme column, and three past it,
                // so long as they stay 3 px outside the shape on this row.
                for k in -5...3 {
                    let x = Int(leftExtreme.rounded(.down)) + k
                    guard Double(x + 1) < leftExtreme + inset - 3 else { continue }
                    let kink = abs(brightness(x, y) - (brightness(x - 1, y) + brightness(x + 1, y)) / 2)
                    worst.left = max(worst.left, kink)
                }
                for k in -5...3 {
                    let x = Int(rightExtreme.rounded(.up)) - 1 - k
                    guard Double(x - 1) > rightExtreme - inset + 3 else { continue }
                    let kink = abs(brightness(x, y) - (brightness(x - 1, y) + brightness(x + 1, y)) / 2)
                    worst.right = max(worst.right, kink)
                }
            }
        }
        return worst
    }

    /// No stray line sits at either end of the pill or the strip: every state
    /// that draws a capsule, in both appearances.
    private static func testCapsuleEdgesAreClean() {
        let icon = NSWorkspace.shared.icon(forFile: "/System/Applications/Notes.app")
        func context(_ mode: String) -> HUDSessionContext {
            HUDSessionContext(appIcon: icon, appID: "x", modeName: mode, switchable: true)
        }
        let modes = ModeRules.switchOrder(choices())
        let cases: [(String, Bool, (HUDModel) -> Void)] = [
            ("standby hover", false, { m in
                m.state = .standby; m.standbyContext = context("Note"); m.pointerOverStandby = true }),
            ("recording", false, { m in
                m.state = .listening; m.recordingStart = Date(timeIntervalSinceNow: -15)
                m.sessionContext = context("Note") }),
            ("recording strip", true, { m in
                m.state = .listening; m.recordingStart = Date(timeIntervalSinceNow: -9)
                m.sessionContext = context("Email")
                m.strip = HUDModeStrip(kind: .choose, modes: modes, selectedName: "Email") }),
            ("retry strip", true, { m in
                m.state = .standby
                m.strip = HUDModeStrip(kind: .retry, modes: modes, selectedName: "Note") }),
            ("rule offer", false, { m in
                m.state = .ruleOffer(mode: "Note", appName: "Notes", bundleID: "com.apple.Notes") }),
        ]
        for dark in [false, true] {
            for (name, strip, configure) in cases {
                guard let kinks = edgeKinks(dark: dark, strip: strip, configure: configure) else {
                    expect(false, "the \(name) rendered (\(dark ? "dark" : "light"))"); continue
                }
                for (side, kink) in [("left", kinks.left), ("right", kinks.right)] {
                    expect(kink <= 2.0,
                           "no stray line at the \(side) end of the \(name) (\(dark ? "dark" : "light"); worst kink \(String(format: "%.1f", kink)))")
                }
            }
        }
    }

    // MARK: - Retry keys

    /// A real controller whose pill counts as open but never reaches the screen.
    private static func retryKeyController(
        directory: URL, tracker: AppContextTracker, hud: HUDPanel
    ) -> DictationController {
        let supervisor = EngineSupervisor.forSelftest(
            commandSink: { _ in }, readyOverride: { true }, restartSink: {})
        return DictationController(
            supervisor: supervisor, contextTracker: tracker, hud: hud,
            history: HistoryStore(url: directory.appendingPathComponent("history.sqlite3")),
            sounds: SoundPlayer(cues: [], enabled: { false }, onCue: { _ in }),
            dictionary: DictionaryRepository(
                stateURL: directory.appendingPathComponent("dictionary_sync.json"),
                configURL: directory.appendingPathComponent("config.json"),
                learnedURL: directory.appendingPathComponent("learned.json"),
                autoURL: directory.appendingPathComponent("auto_learned.json"),
                deviceID: "mac-a", now: { Date(timeIntervalSince1970: 100) }, reload: {}),
            pasteboard: NSPasteboard(name: NSPasteboard.Name(
                "com.velora.selftest.retrykeys.\(UUID().uuidString)")),
            capture: AudioCapture(
                source: OrderedMicrophone(log: { _ in }), scheduleStartupCheck: { _, _ in }),
            mediaPlayback: MediaPlaybackCoordinator(
                snapshot: { .init(processes: [], playing: []) },
                postToggle: { false }, schedule: { _, _ in }),
            audioMuffle: UnavailableAudioMuffleController(),
            micAuthorized: { true }, secureInputActive: { false }, recordingLimit: { 3_600 })
    }

    private static func retryWindow(_ element: AXUIElement? = nil, lasting: TimeInterval = RetryWindow.duration) -> RetryWindow {
        RetryWindow(
            session: "s", bundleID: "com.test.app", appName: "Test", inserted: "hello",
            mode: "Default", expires: Date().addingTimeInterval(lasting),
            inputBaseline: UserInputActivity.selectionSnapshot(), element: element)
    }

    /// With no dictation key held, Tab, Shift-Tab, the digits, Return and Esc
    /// are the app's in every HUD state, whatever the Retry window or an offer
    /// is doing. The real controller sits behind the monitor.
    private static func testHUDTakesNoKeysAfterADictation() {
        let directory = scratchDirectory("nokeys")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hud = HUDPanel(pillEnabled: { true }, ordersWindow: false)
        let controller = retryKeyController(directory: directory, tracker: AppContextTracker(), hud: hud)
        let monitor = HotkeyMonitor()
        monitor.delegate = controller
        monitor.hotkey = .rightOption
        let shift = CGEventFlags.maskShift.rawValue
        let keys: [(label: String, code: Int64, flags: UInt64)] =
            [("Tab", 48, 0), ("Shift-Tab", 48, shift), ("Return", 36, 0), ("Enter", 76, 0), ("Esc", 53, 0)]
            + HUDKey.digitKeyCodes.keys.sorted().map { ("digit \(HUDKey.digitKeyCodes[$0]!)", $0, 0) }
        let states: [(String, HUDState)] = [
            ("hidden", .hidden(.success)), ("idle", .standby), ("inserted", .inserted),
            ("rule offer", .ruleOffer(mode: "Note", appName: "Notes", bundleID: "x")),
            ("notice", .notice(symbol: "info.circle", message: "Copied")), ("error", .error("x")),
        ]
        let modes = ModeRuleStore.shared.switchOrder
        for (stateName, state) in states {
            for windowOpen in [false, true] {
                for stripOpen in [false, true] {
                    controller.selftestArmRetry(retryWindow())
                    if !windowOpen { controller.nonHotkeyKeyDown() }
                    hud.transition(to: state)
                    hud.setStrip(stripOpen
                        ? HUDModeStrip(kind: .retry, modes: modes, selectedName: nil) : nil)
                    for key in keys {
                        let taken = monitor.handleKeyDown(keyCode: key.code, flags: key.flags, isRepeat: false)
                        let repeated = monitor.handleKeyDown(keyCode: key.code, flags: key.flags, isRepeat: true)
                        let released = monitor.handleKeyUp(keyCode: key.code)
                        expect(!taken && !repeated && !released,
                               "\(key.label) passes through untouched (\(stateName), window \(windowOpen), strip \(stripOpen))")
                    }
                }
            }
        }
        expect(HUDKey(keyCode: 36) == nil && HUDKey(keyCode: 76) == nil && HUDKey(keyCode: 53) == nil,
               "Return, Enter and Escape are not HUD keys at all")
        hud.setStrip(nil)
        hud.transition(to: .hidden(.success))
    }

    /// After an insert, hovering the pill opens "Retry in…"; a click on a chip
    /// retries in that mode; leaving, the clock, a new take, an app switch, a
    /// click elsewhere or a key closes it.
    private static func testRetryIsHoverAndClickOnly() {
        let directory = scratchDirectory("retryhover")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracker = AppContextTracker()
        let hud = HUDPanel(pillEnabled: { true }, ordersWindow: false)
        let controller = retryKeyController(directory: directory, tracker: tracker, hud: hud)
        var requested: [String] = []
        controller.selftestRetryRequested = { requested.append($0) }
        let modes = ModeRuleStore.shared.switchOrder
        guard modes.count > 1 else { expect(false, "packaged modes exist for the Retry strip"); return }

        func arm(lasting: TimeInterval = RetryWindow.duration) {
            controller.selftestArmRetry(retryWindow(lasting: lasting))
            hud.setStrip(nil)
            hud.transition(to: .hidden(.success))
        }

        arm()
        controller.selftestHover(true)
        guard let strip = hud.model.strip, strip.kind == .retry else {
            expect(false, "hovering the pill within five seconds opens Retry in…"); return
        }
        expect(strip.items.allSatisfy { $0.digit == nil },
               "the Retry strip shows no digit keycaps: digits do nothing there")
        expect(HUDModeStrip(kind: .choose, modes: modes, selectedName: nil).items.first?.digit == 1,
               "the recording strip keeps its keycaps")

        hud.model.onStripPick?(modes[1].id)
        expect(requested == [modes[1].name], "a chip click retries once, in that mode (got \(requested))")

        // What does not open it.
        for (label, state) in [
            ("a rule offer", HUDState.ruleOffer(mode: "Note", appName: "Notes", bundleID: "x")),
            ("a notice", .notice(symbol: "exclamationmark.triangle", message: "Inserted, 1 part missing")),
            ("an error", .error("x")),
        ] {
            arm(); hud.transition(to: state); controller.selftestHover(true)
            expect(hud.model.strip == nil, "hovering over \(label) does not open Retry")
        }
        arm(lasting: -1); controller.selftestHover(true)
        expect(hud.model.strip == nil, "hovering after the five seconds opens nothing")
        arm(); UserInputActivity.keyPressed(0); UserInputActivity.keyReleased(0)
        controller.selftestHover(true)
        expect(hud.model.strip == nil, "hovering after another key opens nothing")

        // What closes it.
        arm(); controller.selftestHover(true)
        controller.selftestHover(false)
        expect(hud.model.strip == nil, "moving the pointer away closes it")
        arm(); controller.selftestHover(true)
        controller.nonHotkeyInput()
        expect(hud.model.strip == nil && controller.selftestRetry == nil, "a click elsewhere closes it")
        arm(); controller.selftestHover(true)
        controller.nonHotkeyKeyDown()
        expect(hud.model.strip == nil && controller.selftestRetry == nil, "a key closes it")
        arm(); controller.selftestHover(true)
        tracker.onActivate?(NSRunningApplication.current)
        expect(hud.model.strip == nil && controller.selftestRetry == nil, "switching apps closes it")
        arm(); controller.selftestHover(true)
        controller.hotkeyDown()
        expect(hud.model.strip == nil && controller.selftestRetry == nil, "a new recording closes it")
        controller.cancel()
        hud.transition(to: .hidden(.success))
    }

    // MARK: - Clipboard freshness

    /// Velora's own paste and restore are not the user's copy.
    private static func testClipboardFreshnessIgnoresOwnWrites() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var clock = Date(timeIntervalSince1970: 5_000)
        let watcher = ClipboardChangeWatcher(pasteboard: board, now: { clock })
        watcher.setRunning(true)
        defer { watcher.setRunning(false) }
        let wants = ModeChoice(name: "Reply", contextClipboard: true)
        func clipboardSent() -> String? {
            DictationContextCapture.capture(
                mode: wants, pageURL: nil, selection: { nil },
                watcher: watcher, pasteboard: board).clipboard
        }

        board.clearContents()
        board.setString("the user's old copy", forType: .string)
        watcher.poll()                              // T: the copy
        clock = clock.addingTimeInterval(20)

        // Paste-and-restore, 20 s later.
        let inserter = TextInserter(pasteboard: board)
        let saved = TextInserter.snapshotItems(from: board)
        inserter.stageFinalOutput("dictated words")
        watcher.poll()
        clock = clock.addingTimeInterval(0.8)
        TextInserter.restore(saved, to: board, ifUnchanged: board.changeCount)
        watcher.poll()                              // the tick after the restore
        clock = clock.addingTimeInterval(1)
        expect(board.string(forType: .string) == "the user's old copy", "the restore put the old clipboard back")
        expect(clipboardSent() == nil,
               "a take 1 s after Velora's restore does not send the 20 s-old clipboard")

        // The copy-on-failure and a retry's copy are Velora's too.
        inserter.copyToClipboard("retried text")
        watcher.poll()
        clock = clock.addingTimeInterval(1)
        expect(clipboardSent() == nil, "Velora's own copy is never a fresh clipboard")

        // A real copy by anything else counts.
        board.clearContents()
        board.setString("an external copy", forType: .string)
        clock = clock.addingTimeInterval(1)
        expect(clipboardSent() == "an external copy",
               "a real external copy 1 s before the take is sent")

        // Velora writing after an external copy keeps that copy's stamp out of the way.
        clock = clock.addingTimeInterval(10)
        inserter.copyToClipboard("later")
        clock = clock.addingTimeInterval(1)
        expect(clipboardSent() == nil, "a write by Velora after an old copy stays not fresh")
    }

    // MARK: - Latches

    /// A key-up lost while the tap was off must not leave a latch behind.
    private static func testStaleLatchesNeverEatKeys() {
        let monitor = HotkeyMonitor()
        let delegate = HotkeySelftestDelegate()
        monitor.delegate = delegate
        monitor.hotkey = .rightOption
        let shortcut = Hotkey(
            keyCode: 45, modifiers: CGEventFlags.maskControl.rawValue, isModifierOnly: false)
        monitor.modeShortcuts = [(shortcut, "Note")]
        let control = CGEventFlags.maskControl.rawValue

        expect(monitor.handleKeyDown(keyCode: 45, flags: control, isRepeat: false),
               "the mode shortcut is taken")
        settle()
        expect(delegate.modeShortcutDowns == ["Note"], "its hold begins")
        // The tap is disabled and the key-up never arrives; nothing is held now.
        monitor.resetLatchedState(preservePhysicallyHeldCombos: true)
        settle()
        expect(delegate.modeShortcutUps == ["Note"],
               "a reset with the key physically up releases the hold")
        expect(!monitor.handleKeyDown(keyCode: 45, flags: 0, isRepeat: false),
               "after the reset a plain press of that letter is the app's")
        _ = monitor.handleKeyUp(keyCode: 45)
        let ups = delegate.modeShortcutUps.count

        // Without a reset, a fresh press with other modifiers is still the app's,
        // and the stale hold ends instead of being stopped by the next key-up.
        expect(monitor.handleKeyDown(keyCode: 45, flags: control, isRepeat: false), "taken again")
        expect(!monitor.handleKeyDown(keyCode: 45, flags: 0, isRepeat: false),
               "a plain press of the shortcut's key while it is latched is not consumed")
        settle()
        expect(delegate.modeShortcutUps.count == ups + 1, "the stale hold was released once")
        expect(!monitor.handleKeyUp(keyCode: 45) && delegate.modeShortcutUps.count == ups + 1,
               "its key-up neither reaches the controller again nor is eaten")
        // Autorepeat of a genuinely held shortcut stays ours.
        expect(monitor.handleKeyDown(keyCode: 45, flags: control, isRepeat: false), "latched")
        expect(monitor.handleKeyDown(keyCode: 45, flags: 0, isRepeat: true),
               "autorepeat of a held shortcut is consumed even after its modifier is released")
        _ = monitor.handleKeyUp(keyCode: 45)

        // A mode-switch key latched while the tap missed its key-up.
        let held = HotkeyMonitor()
        let heldDelegate = HotkeySelftestDelegate()
        heldDelegate.modeSwitchArmed = true
        held.delegate = heldDelegate
        held.hotkey = .rightOption
        held.handleFlagsChanged(keyCode: 61, flags: optionFlag)
        expect(held.handleKeyDown(keyCode: tabKey, flags: optionFlag, isRepeat: false),
               "Tab moves the mode while the dictation key is held")
        held.resetLatchedState()
        expect(!held.handleKeyUp(keyCode: tabKey),
               "after a reset with Tab physically up, its latch is gone and its key-up is not eaten")
    }

    // MARK: - Release path

    private final class OrderedMicrophone: MicrophoneStreamCapturing {
        let log: (String) -> Void
        var starts: [(Result<Void, Error>) -> Void] = []
        var buffers: [(AVAudioPCMBuffer) -> Void] = []
        init(log: @escaping (String) -> Void) { self.log = log }
        func start(
            persistedUID: String?, recoversLostInput: @escaping () -> Bool,
            onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
            onFailure: @escaping (String) -> Void,
            completion: @escaping (Result<Void, Error>) -> Void
        ) {
            log("capture.start")
            starts.append(completion)
            buffers.append(onBuffer)
        }
        func stop(completion: @escaping () -> Void) {
            log("capture.stop")
            completion()
        }
    }

    /// Takes one take through the real controller and returns what happened,
    /// in order: engine commands, capture, and cues.
    private static func runOrderedTake(
        soundsOn: Bool, pickAfterStart: Bool = false, startIn: ModeChoice? = nil,
        backToAuto: Bool = false
    ) -> (events: [String], commands: [[String: Any]]) {
        let directory = scratchDirectory("order")
        defer { try? FileManager.default.removeItem(at: directory) }
        var events: [String] = []
        var commands: [[String: Any]] = []
        let source = OrderedMicrophone(log: { events.append($0) })
        let sounds = SoundPlayer(
            cues: [], enabled: { soundsOn }, onCue: { events.append("cue:\($0.rawValue)") })
        let supervisor = EngineSupervisor.forSelftest(
            commandSink: { commands.append($0); events.append("cmd:\($0["cmd"] as? String ?? "?")") },
            readyOverride: { true }, restartSink: {})
        let hud = HUDPanel(pillEnabled: { false })
        let controller = DictationController(
            supervisor: supervisor, contextTracker: AppContextTracker(),
            hud: hud,
            history: HistoryStore(url: directory.appendingPathComponent("history.sqlite3")),
            sounds: sounds,
            dictionary: DictionaryRepository(
                stateURL: directory.appendingPathComponent("dictionary_sync.json"),
                configURL: directory.appendingPathComponent("config.json"),
                learnedURL: directory.appendingPathComponent("learned.json"),
                autoURL: directory.appendingPathComponent("auto_learned.json"),
                deviceID: "mac-a", now: { Date(timeIntervalSince1970: 100) }, reload: {}),
            pasteboard: NSPasteboard(name: NSPasteboard.Name(
                "com.velora.selftest.order.\(UUID().uuidString)")),
            capture: AudioCapture(source: source, scheduleStartupCheck: { _, _ in }),
            // Nothing here may touch what the owner is playing.
            mediaPlayback: MediaPlaybackCoordinator(
                snapshot: { .init(processes: [], playing: []) },
                postToggle: { false }, schedule: { _, _ in }),
            audioMuffle: UnavailableAudioMuffleController(),
            micAuthorized: { true }, secureInputActive: { false }, recordingLimit: { 3_600 })
        // A mode picked on the idle pill: the next take starts in it.
        if let startIn { hud.model.onStripPick?(startIn.id) }
        controller.hotkeyDown()
        guard let started = source.starts.first, let feed = source.buffers.first else {
            return (events, commands)
        }
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        for index in 0..<1600 { buffer.floatChannelData![0][index] = 0.1 }
        started(.success(()))
        feed(buffer)
        _ = waitUntil(timeout: 2) { controller.isRecording }
        if pickAfterStart {
            // Choose a mode other than the one this app gets on its own.
            let context = commands.last { $0["cmd"] as? String == "start" }?["context"] as? [String: Any]
            let auto = ModeRuleStore.shared.resolve(bundleID: context?["bundle_id"] as? String)?.mode.name
            let order = ModeRuleStore.shared.switchOrder
            if let index = order.firstIndex(where: {
                $0.name.caseInsensitiveCompare(auto ?? "") != .orderedSame }), index < 9 {
                expect(controller.modeSwitchArmed, "a hotkey take of ordinary dictation can change mode")
                controller.modeSwitchKey(.digit(index + 1))
                pickedMode = order[index].name
            }
        }
        if backToAuto {
            // Back to the mode this app gets on its own.
            let context = commands.last { $0["cmd"] as? String == "start" }?["context"] as? [String: Any]
            let auto = ModeRuleStore.shared.resolve(bundleID: context?["bundle_id"] as? String)?.mode.name
            let order = ModeRuleStore.shared.switchOrder
            if let index = order.firstIndex(where: {
                $0.name.caseInsensitiveCompare(auto ?? "") == .orderedSame }), index < 9 {
                controller.modeSwitchKey(.digit(index + 1))
                autoMode = order[index].name
            }
        }
        controller.hotkeyUp()           // a tap locks the take on…
        controller.hotkeyDown()         // …and the next press ends it
        _ = waitUntil(timeout: 2) { events.contains("cmd:stop") }
        expect(!controller.modeSwitchArmed, "a take on its way to the engine cannot change mode")
        controller.cancel()
        return (events, commands)
    }

    private static var pickedMode: String?
    private static var autoMode: String?

    /// Codex review, High: a take started in a picked mode and switched back
    /// to the app's own mode sent no mode on `stop`, so the engine kept the
    /// mode from `start` (and its auto-send).
    private static func testSwitchBackToAutoRidesOnStop() {
        // One of the first two modes is not the mode this app gets on its own.
        for candidate in ModeRuleStore.shared.switchOrder.prefix(2) {
            autoMode = nil
            let take = runOrderedTake(soundsOn: false, startIn: candidate, backToAuto: true)
            let start = take.commands.first { $0["cmd"] as? String == "start" }
            guard let startedIn = (start?["context"] as? [String: Any])?["mode"] as? String else {
                continue  // the candidate was the app's own mode: no pick
            }
            expect(startedIn == candidate.name, "the take starts in the picked mode")
            let stop = take.commands.last { $0["cmd"] as? String == "stop" }
            expect(autoMode != nil && autoMode != startedIn,
                   "the app's own mode is another mode (got \(String(describing: autoMode)))")
            expect(stop?["mode"] as? String == autoMode,
                   "switching back sends the app's own mode on stop, replacing the one from start (got \(String(describing: stop?["mode"])))")
            return
        }
        expect(false, "the packaged modes give a mode other than the app's own to start in")
    }

    /// A mode chosen while the key is held rides on `stop`, once; a take with
    /// no choice sends no mode at all, so the engine resolves it as always.
    private static func testModePickRidesOnStop() {
        pickedMode = nil
        let picked = runOrderedTake(soundsOn: false, pickAfterStart: true)
        let stop = picked.commands.last { $0["cmd"] as? String == "stop" }
        expect(pickedMode != nil, "the packaged modes give a mode other than the app's own")
        expect(stop?["mode"] as? String == pickedMode,
               "the chosen mode is sent on stop (got \(String(describing: stop?["mode"])) for \(String(describing: pickedMode)))")
        let start = picked.commands.first { $0["cmd"] as? String == "start" }
        expect(!((start?["context"] as? [String: Any])?["mode"] is String),
               "a pick made after the start is not on the start command")

        let plain = runOrderedTake(soundsOn: false)
        let plainStop = plain.commands.last { $0["cmd"] as? String == "stop" }
        expect(plainStop != nil && plainStop?["mode"] == nil,
               "a take nobody switched sends no mode: the next dictation resolves normally")
        let plainContext = plain.commands.first { $0["cmd"] as? String == "start" }?["context"] as? [String: Any]
        expect(plainContext?["mode"] is NSNull, "the start command leaves the mode to the engine")
    }

    private static func testReleaseCueOrder() {
        testModePickRidesOnStop()
        testSwitchBackToAutoRidesOnStop()
        let events = runOrderedTake(soundsOn: true).events
        func index(_ name: String) -> Int? { events.firstIndex(of: name) }
        expect(index("cmd:warm") != nil && index("cmd:start") != nil && index("capture.start") != nil,
               "the take warmed, started and opened the microphone (got \(events))")
        if let warm = index("cmd:warm"), let start = index("cmd:start"), let open = index("capture.start") {
            expect(warm < start && start < open,
                   "warm goes to the engine before the microphone opens, so before any audio (got \(events))")
        }
        if let cue = index("cue:prestop"), let stop = index("capture.stop") {
            expect(cue < stop, "the release cue fires before capture stops (got \(events))")
            expect(stop == cue + 1,
                   "nothing else runs between the release cue and capture.stop (got \(events))")
        } else {
            expect(false, "the take played its release cue and stopped capture (got \(events))")
        }
        expect(index("cmd:stop").map { stopIndex in
            index("capture.stop").map { $0 < stopIndex } ?? false } == true,
               "the stop command follows the drained capture")

        let quiet = runOrderedTake(soundsOn: false).events
        expect(!quiet.contains { $0.hasPrefix("cue:") },
               "no cue plays with sounds off (got \(quiet))")
        expect(quiet.contains("capture.stop") && quiet.contains("cmd:stop"),
               "a take with sounds off still stops and finalizes")
    }
}

extension DictationController {
    /// Selftest driver: a take that never reaches the front app (clipboard
    /// only), or the menu item's stop when one is already running.
    func toggleFromHome() {
        if phase == .idle {
            startRecording(locked: true, delivery: .clipboardOnly)
        } else {
            toggleFromMenu()
        }
    }
}
#endif
