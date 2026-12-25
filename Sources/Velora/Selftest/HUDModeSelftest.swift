// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import AVFoundation
import Foundation
import SwiftUI

/// The pill and the mode keys: mode resolution, pill geometry, held-only
/// switch keys, per-mode shortcuts, the rule offer, Retry, mode context and
/// the release cue.
extension Selftest {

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
        testActionQuestionStaysVisible()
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

    private static let hudIcon = NSImage(size: NSSize(width: 32, height: 32))
    private static let hudEdges: [HUDEdge] = [.leading, .center, .trailing]
    private static let tabKey: Int64 = 48
    private static let optionFlag = CGEventFlags.maskAlternate.rawValue
    private static let controlFlag = CGEventFlags.maskControl.rawValue

    /// A monitor on `hotkey` and its delegate. The monitor holds the delegate
    /// weakly: keep the returned delegate alive while the monitor runs.
    private static func hudMonitor(
        _ hotkey: Hotkey = .rightOption, armed: Bool = false, shortcut: Hotkey? = nil
    ) -> (HotkeyMonitor, HotkeySelftestDelegate) {
        let monitor = HotkeyMonitor()
        let delegate = HotkeySelftestDelegate()
        delegate.modeSwitchArmed = armed
        monitor.delegate = delegate
        monitor.hotkey = hotkey
        if let shortcut { monitor.modeShortcuts = [(shortcut, "Note")] }
        return (monitor, delegate)
    }

    private static func writeMode(_ directory: URL, _ stem: String, _ fields: [String: Any]) {
        var fields = fields
        if fields["name"] == nil { fields["name"] = stem.capitalized }
        try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("\(stem).json"))
    }

    // MARK: - Which mode a dictation gets

    /// Mirrors engine/tests/test_modes_v2.py
    /// ::test_the_most_specific_site_rule_wins_and_sites_beat_apps.
    private static func testModeResolution() {
        let modes = choices()
        func name(_ url: String?, bundle: String?, explicit: String?) -> String? {
            let slug = ScreenContext.siteSlug(forHost: url.flatMap { URL(string: $0)?.host })
            return ModeRules.resolve(modes: modes, bundleID: bundle, siteSlug: slug, url: url, explicit: explicit)?.mode.name
        }
        let chrome = "com.google.Chrome"
        expectTable("resolved mode", [
            (("most specific site rule", "https://github.com/pulls/review-requested", chrome, nil), "Pulls"),
            (("shorter site rule beats app", "https://github.com/sushil/repo", chrome, nil), "Hub"),
            (("no site rule: app rule", "https://example.com", chrome, nil), "Browser"),
            (("explicit pick beats rules", "https://github.com/pulls", chrome, "Note"), "Note"),
            (("unknown pick ignored", "https://github.com/pulls", chrome, "No Such Mode"), "Pulls"),
            (("chat app", nil, "com.tinyspeck.slackmacgap", nil), "Message"),
            (("mail app", nil, "com.apple.mail", nil), "Email"),
            (("unclaimed app", nil, "com.example.unknown", nil), "Default"),
            (("no app", nil, nil, nil), "Default"),
        ] as [((String, String?, String?, String?), String?)]) { name($0.1, bundle: $0.2, explicit: $0.3) }
        let source = ModeRules.resolve(modes: modes, bundleID: chrome, url: "https://github.com/pulls/1")
        expect(source?.source == .site, "the resolution says a website rule chose the mode")
        expect(source?.siteRule == "github.com/pulls", "the resolution names the website rule")
        expect(ModeRules.resolve(modes: [], bundleID: "x") == nil, "no modes resolve to nothing")
        expect(ModeRules.siteDisplayName(url: "https://www.github.com/pulls", slug: nil) == "github.com",
               "the site name drops www")
    }

    private static func testModeRuleStoreReload() {
        let directory = scratchDirectory("store")
        writeMode(directory, "default", ["name": "Default"])
        writeMode(directory, "pulls", ["name": "Pulls", "sites": ["github.com/pulls"], "shortcut": "ctrl+key18"])
        writeMode(directory, "browser", ["name": "Browser", "apps": ["com.google.Chrome"]])
        let center = NotificationCenter()
        let store = ModeRuleStore(directory: directory, observing: center)
        expect(store.resolve(bundleID: "com.google.Chrome", url: "https://github.com/pulls")?.mode.name == "Pulls",
               "the store resolves from the mode files")
        expect(store.shortcutHotkeys.map(\.mode) == ["Pulls"], "the store reads each mode's shortcut")
        expect(store.shortcutHotkeys.first?.hotkey.keyCode == 18, "the shortcut keeps its key")
        writeMode(directory, "hub", ["name": "Hub", "sites": ["github.com"]])
        expect(store.choice(named: "Hub") == nil, "the store is a cache until told to reload")
        center.post(name: .veloraModesChanged, object: nil)
        expect(store.choice(named: "hub")?.name == "Hub", "the store reloads when the modes change")
        expect(store.switchOrder.first?.name == "Default", "Default comes first in the switch order")
    }

    private static func testModeSwitchOrderAndKeys() {
        let order = ModeRules.switchOrder(choices().reversed())
        expect(order.first?.name == "Default", "Default leads the order whatever the list order was")
        expect(order.count == choices().count, "the order keeps every mode")
        let list = choices()
        expectTable("switch target", [
            ((HUDKey.tab(reverse: false), "Default"), "Message"),
            ((.tab(reverse: true), "Default"), "Browser"),  // Shift-Tab wraps to the last
            ((.tab(reverse: false), "Browser"), "Default"),  // Tab wraps to the first
            ((.tab(reverse: false), nil), "Default"),  // nothing chosen starts at the top
            ((.digit(4), "Default"), "Note"),
            ((.digit(9), nil), "Browser"),
            ((.digit(10), nil), nil),  // past the end does nothing
        ] as [((HUDKey, String?), String?)]) { ModeSwitchKeys.target(for: $0.0, order: list, current: $0.1)?.name }
        let strip = HUDModeStrip(kind: .choose, modes: list, selectedName: "Note")
        expect(strip.items.first { $0.name == "Note" }?.digit == 4, "the strip numbers its chips as the digits count")
        expect(strip.selectedID == "note" && strip.title == nil, "the choose strip selects the mode and has no title")
        expect(HUDModeStrip(kind: .retry, modes: list, selectedName: nil).title == "Retry in…", "the Retry strip is titled")
    }

    // MARK: - Geometry

    /// Every pill state holds what it draws: content fits its capsule, and
    /// every capsule fits the panel.
    private static func testPillGeometryFitsEveryState() {
        let panelInner = HUDPanel.panelSize.width - HUDGeometry.panelEdgePadding * 2
        let names = [
            "Note", "Default", "A very long custom mode name that no pill could ever hold",
            "Terminal · English", "Model fallback",
        ]
        let sites = [nil, "github.com", "a-remarkably-long-subdomain.example-company.co.uk"]
        let tiers = [HUDGeometry.TimerTier.minutes, .hours, .tensOfHours]
        var cases = 0
        for name in names {
            for site in sites {
                for switchable in [false, true] {
                    for icon in [nil, hudIcon] {
                        let context = HUDSessionContext(
                            appIcon: icon, appID: "com.example.app", modeName: name, siteName: site, switchable: switchable)
                        let chip = HUDGeometry.chipWidth(for: context)
                        expect(chip <= HUDGeometry.maximumChipWidth + 0.01, "the chip stops at its limit for \(name)")
                        for tier in tiers {
                            for state in [HUDState.listening, .transcribing] {
                                let size = HUDView.capsuleMetrics(for: state, context: context, timer: tier).size
                                let content = HUDGeometry.recordingContentWidth(chipWidth: chip, timer: tier)
                                cases += 1
                                expect(content <= size.width + 0.01,
                                       "content \(content) fits capsule \(size.width) (\(name), \(site ?? "-"), \(tier))")
                                expect(size.width <= panelInner + 0.01, "capsule \(size.width) fits the panel (\(name))")
                            }
                        }
                        let live = HUDSessionContext(
                            appIcon: icon, appID: "x", modeName: name, siteName: site, livePreview: true, switchable: switchable)
                        let card = HUDView.capsuleMetrics(for: .listening, context: live).size
                        let liveChip = HUDGeometry.chipWidth(for: live, limit: HUDGeometry.liveChipLimit)
                        cases += 1
                        expect(liveChip <= HUDGeometry.liveChipLimit + 0.01, "the live chip stops at its limit (\(name))")
                        expect(HUDGeometry.liveChipOriginX + liveChip + HUDGeometry.liveChipPadding * 2 <= card.width,
                               "the live card's footer holds the chip for \(name)")
                        expect(card.width <= panelInner + 0.01, "the live card fits the panel's width")
                        expect(card.height <= HUDPanel.panelSize.height, "the live card fits the panel's height")
                    }
                }
            }
        }
        expect(cases > 100, "the geometry sweep ran (\(cases) cases)")

        // A longer timer never narrows the pill, and widens it when the timer is what the row is made of.
        let plain = HUDSessionContext(appIcon: hudIcon, modeName: "Terminal · English", siteName: "github.com", switchable: true)
        let capsules = tiers.map { HUDView.capsuleMetrics(for: .listening, context: plain, timer: $0).size.width }
        let timers = tiers.map(HUDGeometry.recordingTimerWidth)
        expect(capsules[0] <= capsules[1] && capsules[1] <= capsules[2], "a longer timer never narrows the capsule")
        expect(timers[0] < timers[1] && timers[1] < timers[2], "each timer tier reserves more width for its digits")
        expectTable("timer tier", [(3_599, .minutes), (3_600, .hours), (36_000, .tensOfHours)] as [(Int, HUDGeometry.TimerTier)]) {
            HUDGeometry.TimerTier(seconds: $0)
        }

        // The idle pill with the pointer over it.
        for name in names {
            for site in sites {
                let context = HUDSessionContext(appIcon: hudIcon, appID: "x", modeName: name, siteName: site, switchable: true)
                let size = HUDView.capsuleMetrics(for: .standby, context: nil, standby: context).size
                let chip = HUDGeometry.standbyChipWidth(context)
                let content = HUDGeometry.standbyInset * 2 + chip + VeloraSpacing.s + HUDGeometry.standbyGlyphWidth
                expect(content <= size.width + 0.01, "the widened idle pill holds its chip for \(name)")
                expect(size.width <= panelInner + 0.01, "the widened idle pill fits the panel for \(name)")
                expect(chip <= HUDGeometry.standbyChipLimit + HUDGeometry.chipChevronGap + 0.01,
                       "the idle chip stops at its limit for \(name)")
            }
        }

        let offer = HUDState.ruleOffer(
            mode: "A very long custom mode name", appName: "An App With A Rather Long Name", bundleID: "x")
        let others: [HUDState] = [
            .inserted, .error("x"), .notice(symbol: "x", message: String(repeating: "word ", count: 40)),
            .meeting(title: "t", systemAudio: true),
            .actionConfirm(title: "Send this in Slack?", detail: String(repeating: "word ", count: 40)),
        ]
        for state in [offer] + others {
            expect(HUDView.capsuleMetrics(for: state, context: nil).size.width <= panelInner + 0.01, "\(state) fits the panel")
        }
        let tallest = HUDGeometry.liveCardHeight / 2 + HUDPanel.panelSize.height / 2 + HUDGeometry.stripGap
        expect(HUDPanel.panelSize.height >= tallest + HUDGeometry.stripHeight,
               "the strip fits above the tallest live card inside the panel")
    }

    private static func testStripAndChipRects() {
        let panel = NSRect(origin: .zero, size: HUDPanel.panelSize)
        let many = (1...14).map { ModeChoice(name: "A mode called number \($0) with a long name") }
        let note = HUDSessionContext(appIcon: hudIcon, modeName: "Note", switchable: true)
        let live = HUDSessionContext(appIcon: hudIcon, modeName: "Note", livePreview: true, switchable: true)
        for modes in [Array(choices().prefix(3)), choices(), many] {
            for kind in [HUDModeStrip.Kind.choose, .retry] {
                let strip = HUDModeStrip(kind: kind, modes: modes, selectedName: nil)
                let width = HUDGeometry.stripWidth(strip)
                expect(width <= HUDGeometry.stripMaxWidth + 0.01, "the strip never outgrows its limit (\(modes.count) modes)")
                expect(HUDGeometry.stripMaxWidth <= HUDPanel.panelSize.width, "the strip's limit fits the panel")
                if modes.count <= 6 {
                    expect(abs(width - HUDGeometry.stripContentWidth(strip)) < 0.01, "a short strip shows every mode unscrolled")
                }
                // Whole chips only: the visible run fits its room, holds the selection, and hides the rest.
                for pick in modes.map({ Optional($0.name) }) + [nil] {
                    let paged = HUDModeStrip(kind: kind, modes: modes, selectedName: pick)
                    let range = HUDGeometry.stripVisibleRange(paged)
                    let label = "\(modes.count) modes, \(pick ?? "none")"
                    if !HUDGeometry.stripOverflows(paged) {
                        expect(range == paged.items.indices, "a row that fits shows every mode")
                        continue
                    }
                    let widths = paged.items[range].map(HUDGeometry.stripItemWidth)
                    let used = widths.reduce(0, +) + HUDGeometry.stripItemGap * CGFloat(widths.count - 1)
                    let room = HUDGeometry.stripChipsRoom(paged)
                    expect(!range.isEmpty && used <= room + 0.01, "the visible chips fit beside title and chevrons (\(label))")
                    let anchor = paged.selectedID.flatMap { id in paged.items.firstIndex { $0.id == id } } ?? 0
                    expect(range.contains(anchor), "the selected chip is visible (\(label))")
                    let fits = { (index: Int) in
                        used + HUDGeometry.stripItemGap + HUDGeometry.stripItemWidth(paged.items[index]) <= room
                    }
                    expect(!(range.upperBound < paged.items.count && fits(range.upperBound)),
                           "no further chip after the run would fit (\(label))")
                    expect(!(range.lowerBound > 0 && fits(range.lowerBound - 1)), "no earlier chip would fit (\(label))")
                    let total = HUDGeometry.stripTitleWidth(paged) + HUDGeometry.stripHintWidth * 2 + used + VeloraSpacing.s * 2
                    expect(total <= HUDGeometry.stripWidth(paged) + 0.01, "title, chevrons and chips fit the strip")
                }
                for above in [true, false] {
                    for (state, context) in [(HUDState.standby, HUDSessionContext?.none), (.listening, note), (.listening, live)] {
                        for edge in hudEdges {
                            let rect = HUDPanel.stripHitRect(for: state, edge: edge, context: context, strip: strip, above: above)
                            let place = "\(state), \(edge), above \(above)"
                            expect(panel.contains(rect), "the strip's click region stays in the panel (\(place))")
                            let hit = HUDPanel.hitRect(for: state, edge: edge, context: context)
                            expect(rect.minY >= hit.maxY - 2 || rect.maxY <= hit.minY + 2
                                       || !(rect.intersects(hit) && rect.intersection(hit).height > 6),
                                   "the strip does not sit on the pill (\(place))")
                        }
                    }
                }
            }
        }
        for edge in hudEdges {
            let chip = HUDPanel.chipHitRect(for: .listening, edge: edge, context: note)
            expect(!chip.isEmpty, "a switchable chip is a button (\(edge))")
            expect(HUDPanel.hitRect(for: .listening, edge: edge, context: note).contains(chip), "the chip lies in the pill")
            let plain = HUDSessionContext(appIcon: hudIcon, modeName: "Note")
            expect(HUDPanel.chipHitRect(for: .listening, edge: edge, context: plain).isEmpty,
                   "a chip that cannot switch is not a button")
            let liveChip = HUDPanel.chipHitRect(for: .listening, edge: edge, context: live)
            expect(!liveChip.isEmpty, "the live card's chip is a button (\(edge))")
            expect(HUDPanel.hitRect(for: .listening, edge: edge, context: live).contains(liveChip),
                   "the live card's chip lies in the card (\(edge))")
            let idleChip = HUDPanel.chipHitRect(for: .standby, edge: edge, context: nil, standby: note)
            expect(!idleChip.isEmpty, "the widened idle pill's chip is a button (\(edge))")
            expect(HUDPanel.hitRect(for: .standby, edge: edge, context: nil, standby: note).contains(idleChip),
                   "the widened idle pill's chip lies in it (\(edge))")
            expect(HUDPanel.chipHitRect(for: .standby, edge: edge, context: nil).isEmpty, "the small idle pill has no chip")
        }

        // The rule offer's Yes and No sit inside its pill, and the pill in the panel.
        for (mode, app) in [("Note", "Notes"), ("A very long custom mode name", "An App With A Rather Long Name")] {
            let state = HUDState.ruleOffer(mode: mode, appName: app, bundleID: "x")
            for edge in hudEdges {
                guard let answers = HUDPanel.ruleOfferAnswerRects(for: state, edge: edge) else {
                    expect(false, "the rule offer has answer rects")
                    continue
                }
                let pill = HUDPanel.hitRect(for: state, edge: edge, context: nil)
                expect(panel.contains(pill), "the offer pill sits inside the panel (\(edge))")
                for (name, rect) in [("Yes", answers.yes), ("No", answers.no)] {
                    expect(!rect.isEmpty && pill.contains(rect), "\(name) sits inside the offer pill (\(edge), \(mode))")
                    expect(panel.contains(rect), "\(name) sits inside the panel (\(edge), \(mode))")
                }
                expect(!answers.yes.intersects(answers.no), "Yes and No do not overlap")
                expect(answers.yes.maxX < answers.no.minX, "Yes sits left of No")
            }
        }
        expect(HUDPanel.ruleOfferAnswerRects(for: .standby, edge: .center) == nil, "no other state has offer buttons")

        // The memoized rect follows the strip, the widened pill and the timer tier.
        let cache = HUDHitRectCache()
        let base = HUDHitRectCache.Key(
            frame: NSRect(x: 0, y: 0, width: 500, height: 240), state: .standby, edge: .center, context: nil)
        var widened = base
        widened.standby = note
        var withStrip = base
        withStrip.strip = HUDModeStrip(kind: .choose, modes: choices(), selectedName: nil)
        var below = withStrip
        below.stripAbove = false
        var later = base
        later.timer = .hours
        for key in [base, widened, withStrip, below, later] {
            _ = cache.rect(for: key) { _ in .zero }
        }
        expect(cache.recomputeCount == 5, "the widened pill, the strip, its side and the timer tier each recompute")
    }

    // MARK: - Keys

    private static func testModeSwitchKeysAreHeldOnly() {
        let (monitor, delegate) = hudMonitor(armed: true)
        let shiftFlag = CGEventFlags.maskShift.rawValue
        func down(_ key: Int64, _ flags: UInt64, repeat isRepeat: Bool = false, tap: Bool = true) -> Bool {
            monitor.handleKeyDown(keyCode: key, flags: flags, isRepeat: isRepeat, comboCanBeSuppressed: tap)
        }
        expect(!down(tabKey, 0), "Tab passes through when the dictation key is not held")
        expect(!down(18, 0), "a digit passes through when the dictation key is not held")
        expect(!monitor.handleKeyUp(keyCode: tabKey), "…and so does its key-up")

        monitor.handleFlagsChanged(keyCode: 61, flags: optionFlag)  // hold the dictation key
        expect(down(tabKey, optionFlag), "Tab is consumed while the dictation key is held")
        expect(down(tabKey, optionFlag, repeat: true), "its autorepeat is consumed")
        expect(monitor.handleKeyUp(keyCode: tabKey), "its key-up is consumed")
        expect(!monitor.handleKeyUp(keyCode: tabKey), "…once")
        expect(down(tabKey, optionFlag | shiftFlag), "Shift-Tab is consumed while the dictation key is held")
        _ = monitor.handleKeyUp(keyCode: tabKey)
        expect(down(20, optionFlag), "a digit is consumed while the dictation key is held")
        _ = monitor.handleKeyUp(keyCode: 20)
        expect(!down(tabKey, optionFlag | CGEventFlags.maskCommand.rawValue), "Command-Tab is never taken")
        expect(!down(18, optionFlag | shiftFlag), "Shift-1 is a real chord and is never taken")
        expect(!down(tabKey, optionFlag, tap: false), "without a filtering event tap nothing is consumed")
        let heard: [HUDKey] = [.tab(reverse: false), .tab(reverse: true), .digit(3)]
        expect(waitUntil(timeout: 1) { delegate.modeSwitchKeys == heard },
               "the take hears Tab, Shift-Tab and the digit once each (got \(delegate.modeSwitchKeys))")

        delegate.modeSwitchArmed = false
        expect(!down(tabKey, optionFlag), "Tab passes through when the take cannot change mode")
        delegate.modeSwitchArmed = true
        monitor.handleFlagsChanged(keyCode: 61, flags: 0)
        expect(!down(tabKey, 0), "Tab passes through in a hands-free recording once the key is let go")
        _ = monitor.handleKeyUp(keyCode: tabKey)

        // A combo dictation key counts as held until its own key-up.
        let (combo, comboDelegate) = hudMonitor(Hotkey(keyCode: 2, modifiers: controlFlag, isModifierOnly: false), armed: true)
        defer { withExtendedLifetime(comboDelegate) {} }
        func comboDown(_ key: Int64) -> Bool { combo.handleKeyDown(keyCode: key, flags: controlFlag, isRepeat: false) }
        expect(!comboDown(tabKey), "Tab passes while a combo hotkey is not held")
        _ = combo.handleKeyUp(keyCode: tabKey)
        expect(comboDown(2), "the combo hotkey itself still starts dictation")
        expect(comboDown(tabKey), "Tab is consumed while a combo hotkey is held")
        _ = combo.handleKeyUp(keyCode: tabKey)
        _ = combo.handleKeyUp(keyCode: 2)
        expect(!comboDown(tabKey), "Tab passes again once the combo hotkey is released")
    }

    private static func testModeShortcuts() {
        let shortcut = Hotkey(modeShortcut: "ctrl+key18")!
        let (monitor, delegate) = hudMonitor(shortcut: shortcut)
        func down(_ flags: UInt64, key: Int64 = 18, repeat isRepeat: Bool = false) -> Bool {
            monitor.handleKeyDown(keyCode: key, flags: flags, isRepeat: isRepeat)
        }
        expect(!down(0), "the shortcut's key alone is not the shortcut")
        expect(!down(controlFlag | CGEventFlags.maskShift.rawValue), "extra modifiers are not the shortcut")
        expect(down(controlFlag), "a mode's shortcut is consumed")
        expect(down(controlFlag, repeat: true), "its autorepeat is consumed and starts nothing more")
        expect(monitor.isLatchedComboRepeat(keyCode: 18, isRepeat: true), "the held shortcut's repeat is not physical input")
        expect(monitor.handleKeyUp(keyCode: 18), "its release is consumed")
        expect(waitUntil(timeout: 1) { delegate.modeShortcutUps == ["Note"] }, "one press is one hold: up once")
        expect(delegate.modeShortcutDowns == ["Note"], "one press is one hold: down once (\(delegate.modeShortcutDowns))")
        expect(delegate.hotkeyDownCount == 0, "a mode's shortcut is not the main hotkey")

        // Holding it counts as holding the dictation key: Tab switches mode.
        delegate.modeSwitchArmed = true
        _ = down(controlFlag)
        expect(down(controlFlag, key: tabKey), "Tab is consumed while a mode's shortcut is held")
        _ = monitor.handleKeyUp(keyCode: tabKey)
        _ = monitor.handleKeyUp(keyCode: 18)
        expect(!down(controlFlag, key: tabKey), "…and passes once let go")
        _ = monitor.handleKeyUp(keyCode: tabKey)

        // A global Velora hotkey wins a clash.
        let (global, globalDelegate) = hudMonitor(shortcut, shortcut: shortcut)
        _ = global.handleKeyDown(keyCode: 18, flags: controlFlag, isRepeat: false)
        _ = global.handleKeyUp(keyCode: 18)
        expect(waitUntil(timeout: 1) { globalDelegate.hotkeyDownCount == 1 }, "the main hotkey wins a clash")
        expect(globalDelegate.modeShortcutDowns.isEmpty, "a shortcut equal to the main hotkey is ignored")
        let (send, sendDelegate) = hudMonitor(shortcut: shortcut)
        send.secondaryHotkeys = [.edit: shortcut]
        _ = send.handleKeyDown(keyCode: 18, flags: controlFlag, isRepeat: false)
        _ = send.handleKeyUp(keyCode: 18)
        expect(waitUntil(timeout: 1) { sendDelegate.editHotkeyDownCount == 1 }, "another Velora hotkey wins a clash")
        expect(sendDelegate.modeShortcutDowns.isEmpty, "a shortcut equal to another Velora hotkey is ignored")

        let (open, openDelegate) = hudMonitor(shortcut: shortcut)
        _ = open.handleKeyDown(keyCode: 18, flags: controlFlag, isRepeat: false, comboCanBeSuppressed: false)
        _ = open.handleKeyUp(keyCode: 18)
        settle(0.05)  // a negative: nothing to wait for
        expect(openDelegate.modeShortcutDowns.isEmpty, "a mode's shortcut fails closed without a filtering tap")
        expect(Hotkey(modeShortcut: "ctrl+key18") == shortcut, "a shortcut parses from its stored text")
        expect(shortcut.modeShortcutString == "ctrl+key18", "a shortcut writes its stored text")
        expect(Hotkey(modeShortcut: "nonsense") == nil && Hotkey(modeShortcut: "ctrl") == nil,
               "nonsense and a bare modifier are no shortcut")
    }

    /// A key-up lost while the tap was off must not leave a latch behind.
    private static func testStaleLatchesNeverEatKeys() {
        let (monitor, delegate) = hudMonitor(shortcut: Hotkey(keyCode: 45, modifiers: controlFlag, isModifierOnly: false))
        func down(_ flags: UInt64, repeat isRepeat: Bool = false) -> Bool {
            monitor.handleKeyDown(keyCode: 45, flags: flags, isRepeat: isRepeat)
        }
        expect(down(controlFlag), "the mode shortcut is taken")
        expect(waitUntil(timeout: 1) { delegate.modeShortcutDowns == ["Note"] }, "its hold begins")
        monitor.resetLatchedState(preservePhysicallyHeldCombos: true)  // the tap was off; the key-up never came
        expect(waitUntil(timeout: 1) { delegate.modeShortcutUps == ["Note"] }, "a reset with the key up releases the hold")
        expect(!down(0), "after the reset a plain press of that letter is the app's")
        _ = monitor.handleKeyUp(keyCode: 45)
        let ups = delegate.modeShortcutUps.count

        // Without a reset, a fresh plain press is the app's and ends the stale hold.
        expect(down(controlFlag), "taken again")
        expect(!down(0), "a plain press of the shortcut's key while it is latched is not consumed")
        expect(waitUntil(timeout: 1) { delegate.modeShortcutUps.count == ups + 1 }, "the stale hold was released once")
        expect(!monitor.handleKeyUp(keyCode: 45), "its key-up is not eaten")
        expect(delegate.modeShortcutUps.count == ups + 1, "its key-up does not reach the controller again")
        expect(down(controlFlag), "latched")
        expect(down(0, repeat: true), "autorepeat of a held shortcut is consumed after its modifier is released")
        _ = monitor.handleKeyUp(keyCode: 45)

        let (held, heldDelegate) = hudMonitor(armed: true)
        defer { withExtendedLifetime(heldDelegate) {} }
        held.handleFlagsChanged(keyCode: 61, flags: optionFlag)
        expect(held.handleKeyDown(keyCode: tabKey, flags: optionFlag, isRepeat: false),
               "Tab moves the mode while the dictation key is held")
        held.resetLatchedState()
        expect(!held.handleKeyUp(keyCode: tabKey), "after a reset with Tab up, its key-up is not eaten")
    }

    // MARK: - Rule offer

    private static func testRuleOfferLedger() {
        let defaults = scratchDefaults("ruleoffer")
        let ledger = RuleOfferLedger(defaults: defaults)
        func override(_ mode: String = "Note", in app: String = "com.apple.mail") -> Bool {
            ledger.recordOverride(bundleID: app, mode: mode)
        }
        expect(!override(), "the first override asks nothing")
        expect(override(), "the second override to the same mode in the same app is offered")
        expect(RuleOfferLedger(defaults: defaults).recordOverride(bundleID: "COM.APPLE.MAIL", mode: "note"),
               "the count outlives the ledger and ignores case")
        ledger.recordDeclined(bundleID: "com.apple.mail", mode: "Note")
        expect(override(), "one no still allows another offer")
        ledger.recordDeclined(bundleID: "com.apple.mail", mode: "Note")
        expect(!override(), "two nos silence the offer")
        expect(!override("Email"), "choosing a different mode there starts a new count")
        expect(!override(), "…and the first mode's count started over with it")
        expect(override(), "…so its second override is offered again")
        ledger.recordAccepted(bundleID: "com.apple.mail")
        expect(!override(), "an accepted rule clears the count")
        expect(!override(in: "com.other"), "another app counts on its own")
    }

    private static func testRuleWriter() {
        let directory = scratchDirectory("writer")
        writeMode(directory, "note", ["name": "Note", "prompt": "Keep it tight.", "apps": ["com.apple.Notes"]])
        writeMode(directory, "email", ["name": "Email", "apps": ["com.apple.mail", "com.other"]])
        writeMode(directory, "default", ["name": "Default"])
        func file(_ stem: String) -> Data { try! Data(contentsOf: directory.appendingPathComponent("\(stem).json")) }
        func fields(_ stem: String) -> [String: Any] { (try! JSONSerialization.jsonObject(with: file(stem))) as! [String: Any] }
        func apps(_ stem: String) -> [String] { fields(stem)["apps"] as? [String] ?? [] }
        func assign(_ bundleID: String = "com.apple.mail", to mode: String) -> Bool {
            ModeRuleWriter.assign(bundleID: bundleID, toMode: mode, in: directory)
        }
        expect(assign(to: "note"), "the rule is written")
        expectEqual(apps("note"), ["com.apple.Notes", "com.apple.mail"], "the mode gains the app")
        expectEqual(apps("email"), ["com.other"], "every other mode loses it")
        expect(fields("note")["prompt"] as? String == "Keep it tight.", "the rest of the mode file is kept")
        expect(assign(to: "Note"), "assigning again succeeds")
        expect(apps("note").filter { $0 == "com.apple.mail" }.count == 1, "assigning again adds nothing twice")
        expect(!assign(to: "No Such Mode"), "a mode with no file is refused")

        // A file that is not a valid mode is left alone, and so is everything else.
        let before = file("email")
        try! Data("{ not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
        expect(assign("com.new.app", to: "Email"), "a broken neighbour does not block the rule")
        expect(String(data: file("broken"), encoding: .utf8) == "{ not json", "the broken file is untouched")
        expect(before != file("email"), "the target file did change")
        writeMode(directory, "bad", ["name": "Bad", "formatting": "wildly"])
        let noteBefore = file("note")
        expect(!assign(to: "Bad"), "a malformed target is refused quietly")
        expect(noteBefore == file("note"), "…and no other file was changed for it")
    }

    // MARK: - Retry

    private static func testRetryReplaceVerdict() {
        func verdict(
            _ value: String?, inserted: String = "hello there", same: Bool = true,
            front: String? = "com.app", target: String? = "com.app", at location: Int? = 0
        ) -> InsertedSpan.Verdict {
            InsertedSpan.verdict(
                targetBundleID: target, frontBundleID: front, sameField: same, fieldValue: value, inserted: inserted,
                anchor: location.map { NSRange(location: $0, length: (inserted as NSString).length) })
        }
        func replace(_ location: Int) -> InsertedSpan.Verdict { .replace(NSRange(location: location, length: 11)) }
        expect(verdict("hello there") == replace(0), "a field holding exactly the inserted text is replaced")
        expect(verdict("Dear Sam, hello there. Thanks", at: 10) == replace(10), "the insertion is replaced in a longer field")
        expect(verdict("😀 hello there", at: 3) == replace(3), "the range counts UTF-16 units")
        expect(verdict("hello there, hello there", at: 13) == replace(13), "with the words twice, only the inserted go")
        expect(verdict("hello thre") == .copy(.fieldChanged), "text the user has edited is not replaced")
        expect(verdict("") == .copy(.fieldChanged), "an emptied field is not replaced")
        expect(verdict(nil) == .copy(.unreadable), "a field that cannot be read is not replaced")
        expect(verdict("hello there", same: false) == .copy(.focusMoved), "another field is not replaced")
        expect(verdict("hello there", front: "com.other") == .copy(.focusMoved), "another app is not replaced")
        expect(verdict("hello there", target: nil) == .copy(.focusMoved), "no target app is not replaced")
        expect(verdict("anything", inserted: "") == .copy(.fieldChanged), "nothing inserted means nothing to replace")
        let now = Date()
        let window = RetryWindow(
            session: "s", bundleID: "b", appName: "A", inserted: "x", mode: "Note",
            expires: now.addingTimeInterval(RetryWindow.duration), inputBaseline: 7, element: nil)
        expectTable("Retry window open after", [(0, true), (4.9, true), (5.1, false)] as [(TimeInterval, Bool)]) {
            window.isOpen(at: now.addingTimeInterval($0))
        }
    }

    /// Codex review, High: Retry searched the whole field for the inserted
    /// words, so deleting them let it overwrite the same words elsewhere.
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
            fieldValue: after, caret: NSRange(location: (after as NSString).length, length: 0), inserted: inserted)
        expectEqual(anchor, NSRange(location: (before as NSString).length, length: length),
                    "the text ending at the caret is the insertion, not the earlier same words")
        expect(verdict(after, anchor: anchor) == .replace(anchor!), "untouched, the insertion is replaced where it went in")
        expect(verdict(before, anchor: anchor) == .copy(.fieldChanged), "after deleting it, the earlier words are kept")
        expect(verdict("PS. " + after, anchor: anchor) == .copy(.fieldChanged), "text that moved is not chased")
        expect(verdict(after, anchor: nil) == .copy(.unanchored), "with no recorded place, the field is not searched")
        expect(verdict(after, anchor: NSRange(location: 0, length: length + 3)) == .copy(.fieldChanged),
               "a range of the wrong size replaces nothing")
        expect(verdict(after, anchor: NSRange(location: 400, length: length)) == .copy(.fieldChanged),
               "a range past the end replaces nothing")

        // Where the insertion is, read at insert time; a caret of -1 sits at the end.
        func anchorOf(_ value: String?, caret: Int?, _ text: String) -> NSRange? {
            let end = ((value ?? "") as NSString).length
            return InsertedSpan.anchor(
                fieldValue: value, caret: caret.map { NSRange(location: $0 < 0 ? end : $0, length: 0) }, inserted: text)
        }
        let single = NSRange(location: 2, length: length)
        let twice = inserted + " x " + inserted + " tail"
        expectTable("insertion anchor", [
            (("space typed after it", "x " + inserted + " ", length + 3, inserted), single),
            (("no caret, one occurrence", "x " + inserted, nil, inserted), single),
            (("no caret, words twice", inserted + " and " + inserted, nil, inserted), nil),
            (("caret elsewhere, one occurrence", inserted + " and more", -1, inserted), NSRange(location: 0, length: length)),
            (("caret elsewhere, words twice", twice, -1, inserted), nil),
            (("unreadable field", nil, 0, inserted), nil),
            (("nothing inserted", "anything", 0, ""), nil),
            (("text not there", "no such words", 3, inserted), nil),
        ] as [((String, String?, Int?, String), NSRange?)]) { anchorOf($0.1, caret: $0.2, $0.3) }
    }

    /// Codex review, High: a take started in an auto-send mode and switched
    /// back to the app's own mode still pressed Send.
    private static func testModeAutoSendFollowsTheFinalMode() {
        let modes = [ModeChoice(name: "Default"), ModeChoice(name: "Chat", autoSend: true), ModeChoice(name: "Note")]
        var state = ModeSwitchState()
        func sends(_ reported: String?) -> Bool {
            state.modeAutoSends(reported: reported) { name in
                modes.first { $0.name.caseInsensitiveCompare(name ?? "") == .orderedSame }
            }
        }
        state.autoMode = "Default"
        expect(state.stopMode == nil, "a take nobody named leaves the mode to the engine")
        expect(sends("Chat"), "an app that resolves to an auto-send mode on its own still sends")
        expect(!sends("Note") && !sends(nil) && !sends("Gone"), "no auto-send, no mode or an unknown mode never sends")
        state.override = "Chat"  // started in Chat by its shortcut
        state.named = true
        expect(state.stopMode == "Chat" && sends("chat"), "a take ending in the auto-send mode it started in sends")
        state.override = nil  // switched back to the app's own mode
        expect(state.stopMode == "Default", "stop names the app's own mode once the take was named")
        expect(!sends("Chat"), "a final the engine still ran in Chat does not send after switching away")
        expect(!sends("Default"), "…and the mode it ended in does not auto-send")
        state.override = "Chat"
        expect(sends("Chat"), "switching to an auto-send mode sends, as picked")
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
        var selectionReads = 0
        func capture(_ mode: ModeChoice?) -> DictationContextCapture.Capture {
            DictationContextCapture.capture(
                mode: mode, pageURL: URL(string: "https://github.com/pulls"),
                selection: { selectionReads += 1; return "selected words" }, watcher: watcher, pasteboard: board)
        }
        /// Copies `text` `age` seconds before the next capture; `poll` is the watcher's tick.
        func copy(_ text: String, poll: Bool = true, age: TimeInterval) {
            board.clearContents()
            board.setString(text, forType: .string)
            if poll { watcher.poll() }
            clock = clock.addingTimeInterval(age)
        }
        copy("copied words", poll: false, age: 1)
        var result = capture(wants)
        expect(result.url == "https://github.com/pulls", "the page address is sent")
        expect(result.selection == "selected words", "a mode that asks gets the selection")
        expect(result.clipboard == nil, "a clipboard nobody was watching is not read, even in a mode that asks")
        expect(!watcher.isRunning, "the watcher is off until a mode asks for the clipboard")
        watcher.setRunning(true)
        defer { watcher.setRunning(false) }
        copy("fresh copy", age: 2)
        result = capture(wants)
        expect(result.clipboard == "fresh copy", "a clipboard copied 2 s ago is sent")
        expect(result.captured == ["selection", "clipboard"], "the badges follow what was captured")
        clock = clock.addingTimeInterval(1.5)
        expect(capture(wants).clipboard == nil, "a clipboard copied 3.5 s ago is not sent")
        let bare = capture(plain)
        expect(bare.selection == nil && bare.clipboard == nil, "a mode that asks for neither gets neither")
        expect(bare.url != nil, "a mode that asks for neither still gets the page")
        let before = selectionReads
        _ = capture(plain)
        expect(selectionReads == before, "the selection is not even read for a mode that does not want it")
        expect(capture(nil).selection == nil, "no resolved mode reads nothing")
        for type in DictationContextCapture.unreadableTypes {  // secrets are never read
            board.clearContents()
            board.setString("hunter2", forType: .string)
            board.setString("", forType: NSPasteboard.PasteboardType(type))
            watcher.poll()
            clock = clock.addingTimeInterval(0.5)
            expect(capture(wants).clipboard == nil, "a \(type) item is never sent")
        }
        copy(String(repeating: "a", count: 5_000), age: 0.5)
        expect(capture(wants).clipboard?.count == 2_000, "the clipboard is cut to 2,000 characters")
        expect(DictationContextCapture.bounded("  \n ") == nil, "blank text is dropped")
        expect(DictationContextCapture.bounded(String(repeating: "b", count: 2_001))?.count == 2_000,
               "the selection is cut to 2,000 characters")
        expect(DictationContextCapture.Capture(url: "u", selection: nil, clipboard: "c").payload == ["url": "u", "clipboard": "c"],
               "only what exists goes on the wire")
        watcher.setRunning(false)  // the watcher reads no text: a count change is all it sees
        expect(!watcher.changed(within: 3) && watcher.changedAt == nil, "a stopped watcher forgets the last change")
    }

    /// Velora's own paste and restore are not the user's copy.
    private static func testClipboardFreshnessIgnoresOwnWrites() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var clock = Date(timeIntervalSince1970: 5_000)
        let watcher = ClipboardChangeWatcher(pasteboard: board, now: { clock })
        watcher.setRunning(true)
        defer { watcher.setRunning(false) }
        func clipboardSent() -> String? {
            DictationContextCapture.capture(
                mode: ModeChoice(name: "Reply", contextClipboard: true), pageURL: nil, selection: { nil },
                watcher: watcher, pasteboard: board).clipboard
        }
        func tick(_ seconds: TimeInterval) {
            watcher.poll()
            clock = clock.addingTimeInterval(seconds)
        }
        board.clearContents()
        board.setString("the user's old copy", forType: .string)
        tick(20)
        let inserter = TextInserter(pasteboard: board)
        let saved = TextInserter.snapshotItems(from: board)
        inserter.stageFinalOutput("dictated words")  // paste-and-restore, 20 s after the copy
        tick(0.8)
        TextInserter.restore(saved, to: board, ifUnchanged: board.changeCount)
        tick(1)
        expect(board.string(forType: .string) == "the user's old copy", "the restore put the old clipboard back")
        expect(clipboardSent() == nil, "a take 1 s after Velora's restore does not send the 20 s-old clipboard")
        inserter.copyToClipboard("retried text")
        tick(1)
        expect(clipboardSent() == nil, "Velora's own copy is never a fresh clipboard")
        board.clearContents()
        board.setString("an external copy", forType: .string)
        clock = clock.addingTimeInterval(1)
        expect(clipboardSent() == "an external copy", "a real external copy 1 s before the take is sent")
        clock = clock.addingTimeInterval(10)
        inserter.copyToClipboard("later")
        clock = clock.addingTimeInterval(1)
        expect(clipboardSent() == nil, "a write by Velora after an old copy stays not fresh")
    }

    // MARK: - Capsule silhouette

    /// One HUD state rendered offscreen over a flat background.
    private struct CapsuleRender {
        let model: HUDModel
        let view: NSHostingView<AnyView>
        let window: NSWindow
    }

    private static func capsuleRender(dark: Bool, configure: (HUDModel) -> Void) -> CapsuleRender {
        let model = HUDModel()
        model.edge = .center
        configure(model)
        let size = HUDPanel.panelSize
        let background = dark ? Color(red: 0.10, green: 0.11, blue: 0.13) : Color(red: 0.95, green: 0.94, blue: 0.91)
        let view = NSHostingView(rootView: AnyView(ZStack {
            background
            HUDView(model: model)
        }.environment(\.colorScheme, dark ? .dark : .light)))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        return CapsuleRender(model: model, view: view, window: window)
    }

    /// The worst "kink" at each end of a rendered pill (or its strip): on
    /// every row where the curve has turned away from the end, the columns
    /// outside the shape must fall off smoothly into the shadow. A stray
    /// 1 px line is a large second difference against its neighbours.
    private static func edgeKinks(_ render: CapsuleRender, strip: Bool) -> (left: Double, right: Double)? {
        let (model, view) = (render.model, render.view)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let size = HUDPanel.panelSize
        let scale = Double(rep.pixelsWide) / Double(size.width)
        let standby = model.pointerOverStandby ? model.standbyContext : nil
        let capsule = HUDView.capsuleMetrics(
            for: model.state, context: model.sessionContext, standby: standby, timer: model.timerTier).size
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
            return Double(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0) * 255
        }
        func kink(_ x: Int, _ y: Int) -> Double {
            abs(brightness(x, y) - (brightness(x - 1, y) + brightness(x + 1, y)) / 2)
        }
        var worst = (left: 0.0, right: 0.0)
        for sign in [-1.0, 1.0] {
            var dy = 0.3 * radius
            while dy <= 0.9 * radius {
                defer { dy += 0.5 }
                let y = Int((midFromTop + sign * dy) * scale)
                let inset = (radius - (radius * radius - dy * dy).squareRoot()) * scale  // how far the curve drew back
                // Columns up to the extreme and three past it, while 3 px outside the shape on this row.
                for k in -5...3 {
                    let left = Int(leftExtreme.rounded(.down)) + k
                    if Double(left + 1) < leftExtreme + inset - 3 { worst.left = max(worst.left, kink(left, y)) }
                    let right = Int(rightExtreme.rounded(.up)) - 1 - k
                    if Double(right - 1) > rightExtreme - inset + 3 { worst.right = max(worst.right, kink(right, y)) }
                }
            }
        }
        return worst
    }

    /// No stray line at either end of the pill or the strip, in every state
    /// that draws a capsule, in both appearances.
    private static func testCapsuleEdgesAreClean() {
        let icon = NSWorkspace.shared.icon(forFile: "/System/Applications/Notes.app")
        func context(_ mode: String) -> HUDSessionContext {
            HUDSessionContext(appIcon: icon, appID: "x", modeName: mode, switchable: true)
        }
        let modes = ModeRules.switchOrder(choices())
        let cases: [(name: String, strip: Bool, configure: (HUDModel) -> Void)] = [
            ("standby hover", false, { m in
                m.state = .standby; m.standbyContext = context("Note"); m.pointerOverStandby = true }),
            ("recording", false, { m in
                m.state = .listening; m.recordingStart = Date(timeIntervalSinceNow: -15); m.sessionContext = context("Note") }),
            ("recording strip", true, { m in
                m.state = .listening; m.recordingStart = Date(timeIntervalSinceNow: -9); m.sessionContext = context("Email")
                m.strip = HUDModeStrip(kind: .choose, modes: modes, selectedName: "Email") }),
            ("retry strip", true, { m in
                m.state = .standby; m.strip = HUDModeStrip(kind: .retry, modes: modes, selectedName: "Note") }),
            ("rule offer", false, { m in m.state = .ruleOffer(mode: "Note", appName: "Notes", bundleID: "com.apple.Notes") }),
        ]
        // Build every render first, so they share one SwiftUI settle.
        let renders = [false, true].flatMap { dark in cases.map { (dark, $0, capsuleRender(dark: dark, configure: $0.configure)) } }
        settle(0.3)
        for (dark, item, render) in renders {
            let look = dark ? "dark" : "light"
            guard let kinks = edgeKinks(render, strip: item.strip) else {
                expect(false, "the \(item.name) rendered (\(look))")
                continue
            }
            for (side, kink) in [("left", kinks.left), ("right", kinks.right)] {
                expect(kink <= 2.0, "no stray line at the \(side) end of the \(item.name) (\(look); kink \(Int(kink)))")
            }
        }
    }

    // MARK: - Retry keys, and the release path through the real controller

    private final class OrderedMicrophone: MicrophoneStreamCapturing {
        let log: (String) -> Void
        var starts: [(Result<Void, Error>) -> Void] = []
        var buffers: [(AVAudioPCMBuffer) -> Void] = []
        init(log: @escaping (String) -> Void) { self.log = log }
        func start(
            persistedUID: String?, recoversLostInput: @escaping () -> Bool,
            onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onFailure: @escaping (String) -> Void,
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

    /// A real controller on scratch stores; its engine, microphone and media
    /// are fakes, so nothing here touches what the owner is playing.
    private static func hudController(
        hud: HUDPanel, tracker: AppContextTracker = AppContextTracker(),
        commands: @escaping ([String: Any]) -> Void = { _ in },
        sounds: SoundPlayer = SoundPlayer(cues: [], enabled: { false }, onCue: { _ in }),
        source: OrderedMicrophone = OrderedMicrophone(log: { _ in })
    ) -> DictationController {
        let directory = scratchDirectory("hud-controller")
        func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
        return DictationController(
            supervisor: EngineSupervisor.forSelftest(commandSink: commands, readyOverride: { true }, restartSink: {}),
            contextTracker: tracker, hud: hud, history: HistoryStore(url: file("history.sqlite3")), sounds: sounds,
            dictionary: DictionaryRepository(
                stateURL: file("dictionary_sync.json"), configURL: file("config.json"), learnedURL: file("learned.json"),
                autoURL: file("auto_learned.json"), deviceID: "mac-a", now: { Date(timeIntervalSince1970: 100) }, reload: {}),
            pasteboard: NSPasteboard(name: NSPasteboard.Name("com.velora.selftest.hud.\(UUID().uuidString)")),
            capture: AudioCapture(source: source, scheduleStartupCheck: { _, _ in }),
            mediaPlayback: MediaPlaybackCoordinator(
                snapshot: { .init(processes: [], playing: []) }, postToggle: { false }, schedule: { _, _ in }),
            audioMuffle: UnavailableAudioMuffleController(),
            micAuthorized: { true }, secureInputActive: { false }, recordingLimit: { 3_600 })
    }

    private static func retryWindow(lasting: TimeInterval = RetryWindow.duration) -> RetryWindow {
        RetryWindow(
            session: "s", bundleID: "com.test.app", appName: "Test", inserted: "hello", mode: "Default",
            expires: Date().addingTimeInterval(lasting), inputBaseline: UserInputActivity.selectionSnapshot(), element: nil)
    }

    /// With no dictation key held, Tab, Shift-Tab, the digits, Return and Esc
    /// are the app's in every HUD state, whatever Retry or an offer is doing.
    private static func testHUDTakesNoKeysAfterADictation() {
        let hud = HUDPanel(pillEnabled: { true }, ordersWindow: false)
        let controller = hudController(hud: hud)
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
                    hud.setStrip(stripOpen ? HUDModeStrip(kind: .retry, modes: modes, selectedName: nil) : nil)
                    for key in keys {
                        let taken = monitor.handleKeyDown(keyCode: key.code, flags: key.flags, isRepeat: false)
                        let repeated = monitor.handleKeyDown(keyCode: key.code, flags: key.flags, isRepeat: true)
                        let released = monitor.handleKeyUp(keyCode: key.code)
                        expect(!taken && !repeated && !released,
                               "\(key.label) passes through (\(stateName), window \(windowOpen), strip \(stripOpen))")
                    }
                }
            }
        }
        expect(HUDKey(keyCode: 36) == nil && HUDKey(keyCode: 76) == nil && HUDKey(keyCode: 53) == nil,
               "Return, Enter and Escape are not HUD keys at all")
        hud.setStrip(nil)
        hud.transition(to: .hidden(.success))
    }

    /// A question can always be seen while Return answers it: nothing takes its
    /// place, it shows with the pill off, and a long one gets its height.
    static func testActionQuestionStaysVisible() {
        let question = HUDState.actionConfirm(title: "Send this in Slack?", detail: String(repeating: "word ", count: 60))
        let meeting = HUDState.meetingSuggestion(title: "Standup", source: "Zoom")
        let hud = HUDPanel(pillEnabled: { true }, ordersWindow: false)
        var asking = true
        hud.isAsking = { asking }
        hud.transition(to: question)
        hud.transition(to: meeting)
        expect(hud.model.state == question, "a meeting does not cover the question")
        asking = false
        hud.transition(to: meeting)
        expect(hud.model.state == meeting, "once answered, it may")
        hud.transition(to: .hidden(.cancel))

        let closed = HUDPanel(pillEnabled: { false })
        closed.transition(to: .notice(symbol: "x", message: "Working"))
        expect(!closed.isOnScreen, "fixture: the pill is off")
        closed.transition(to: question)
        expect(closed.isOnScreen, "a question shows even with the pill off")
        closed.transition(to: .notice(symbol: "x", message: "Working"))
        expect(!closed.isOnScreen, "and only the question does")

        for before in [HUDState.standby, .notice(symbol: "x", message: "Working")] {
            let model = HUDModel()
            model.state = before
            let hosting = NSHostingView(rootView: HUDView(model: model))
            let window = axHostWindow(hosting, HUDPanel.panelSize)
            defer { window.contentView = nil }
            _ = waitUntil(timeout: 0.1) { false }
            model.state = question
            let wanted = HUDView.capsuleMetrics(for: question, context: nil).size.height
            var drawn: CGFloat = 0
            _ = waitUntil(timeout: 2) {
                drawn = drawnHeight(hosting)
                return abs(drawn - wanted) <= 24
            }
            expect(wanted > HUDGeometry.height * 1.5 && abs(drawn - wanted) <= 24,
                   "from \(before) a long question is drawn whole: \(drawn) of \(wanted) pt")
        }
    }

    /// Height of what a view draws, in points.
    private static func drawnHeight(_ view: NSView) -> CGFloat {
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 0 }
        view.cacheDisplay(in: view.bounds, to: image)
        let rows = (0..<image.pixelsHigh).filter { y in
            stride(from: 0, to: image.pixelsWide, by: 3).contains { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.3 }
        }
        guard let first = rows.first, let last = rows.last else { return 0 }
        return CGFloat(last - first + 1) * view.bounds.height / CGFloat(image.pixelsHigh)
    }

    /// After an insert, hovering the pill opens "Retry in…" and a chip click
    /// retries; leaving, the clock, a new take, an app switch, a click or a key closes it.
    private static func testRetryIsHoverAndClickOnly() {
        let tracker = AppContextTracker()
        let hud = HUDPanel(pillEnabled: { true }, ordersWindow: false)
        let controller = hudController(hud: hud, tracker: tracker)
        var requested: [String] = []
        controller.selftestRetryRequested = { requested.append($0) }
        let modes = ModeRuleStore.shared.switchOrder
        guard modes.count > 1 else {
            expect(false, "packaged modes exist for the Retry strip")
            return
        }
        func arm(lasting: TimeInterval = RetryWindow.duration) {
            controller.selftestArmRetry(retryWindow(lasting: lasting))
            hud.setStrip(nil)
            hud.transition(to: .hidden(.success))
        }
        func hover(lasting: TimeInterval = RetryWindow.duration, over state: HUDState? = nil) {
            arm(lasting: lasting)
            if let state { hud.transition(to: state) }
            controller.selftestHover(true)
        }
        hover()
        guard let strip = hud.model.strip, strip.kind == .retry else {
            expect(false, "hovering the pill within five seconds opens Retry in…")
            return
        }
        expect(strip.items.allSatisfy { $0.digit == nil }, "the Retry strip shows no digit keycaps")
        expect(HUDModeStrip(kind: .choose, modes: modes, selectedName: nil).items.first?.digit == 1,
               "the recording strip keeps its keycaps")
        hud.model.onStripPick?(modes[1].id)
        expect(requested == [modes[1].name], "a chip click retries once, in that mode (got \(requested))")
        for (label, state) in [
            ("a rule offer", HUDState.ruleOffer(mode: "Note", appName: "Notes", bundleID: "x")),
            ("a notice", .notice(symbol: "exclamationmark.triangle", message: "Inserted, 1 part missing")),
            ("an error", .error("x")),
        ] {
            hover(over: state)
            expect(hud.model.strip == nil, "hovering over \(label) does not open Retry")
        }
        hover(lasting: -1)
        expect(hud.model.strip == nil, "hovering after the five seconds opens nothing")
        arm()
        UserInputActivity.keyPressed(0)
        UserInputActivity.keyReleased(0)
        controller.selftestHover(true)
        expect(hud.model.strip == nil, "hovering after another key opens nothing")
        hover()
        controller.selftestHover(false)
        expect(hud.model.strip == nil, "moving the pointer away closes it")
        let closers: [(String, () -> Void)] = [
            ("a click elsewhere", controller.nonHotkeyInput),
            ("a key", controller.nonHotkeyKeyDown),
            ("switching apps", { tracker.onActivate?(NSRunningApplication.current) }),
            ("a new recording", controller.hotkeyDown),
        ]
        for (label, close) in closers {
            hover()
            close()
            expect(hud.model.strip == nil && controller.selftestRetry == nil, "\(label) closes it")
        }
        controller.cancel()
        hud.transition(to: .hidden(.success))
    }

    /// What one take through the real controller did, in order, and the mode keys it pressed.
    private struct OrderedTake {
        var events: [String] = []
        var commands: [[String: Any]] = []
        var picked: String?
        var auto: String?

        func command(_ name: String, last: Bool = false) -> [String: Any]? {
            last ? commands.last { $0["cmd"] as? String == name } : commands.first { $0["cmd"] as? String == name }
        }
        func startMode() -> Any? { (command("start")?["context"] as? [String: Any])?["mode"] }
    }

    /// One take through the real controller: optionally started in a mode
    /// picked on the idle pill, switched by digit after the start, or
    /// switched back to the app's own mode.
    private static func runOrderedTake(
        soundsOn: Bool, pickAfterStart: Bool = false, startIn: ModeChoice? = nil, backToAuto: Bool = false
    ) -> OrderedTake {
        var take = OrderedTake()
        let source = OrderedMicrophone(log: { take.events.append($0) })
        let hud = HUDPanel(pillEnabled: { false })
        let controller = hudController(
            hud: hud,
            commands: { take.commands.append($0); take.events.append("cmd:\($0["cmd"] as? String ?? "?")") },
            sounds: SoundPlayer(cues: [], enabled: { soundsOn }, onCue: { take.events.append("cue:\($0.rawValue)") }),
            source: source)
        if let startIn { hud.model.onStripPick?(startIn.id) }
        controller.hotkeyDown()
        guard let started = source.starts.first, let feed = source.buffers.first else { return take }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        for index in 0..<1600 { buffer.floatChannelData![0][index] = 0.1 }
        started(.success(()))
        feed(buffer)
        _ = waitUntil(timeout: 2) { controller.isRecording }
        /// Presses the digit of the first mode in the switch order that is (or is not) the app's own.
        func pressDigit(own: Bool) -> String? {
            let context = take.command("start", last: true)?["context"] as? [String: Any]
            let auto = ModeRuleStore.shared.resolve(bundleID: context?["bundle_id"] as? String)?.mode.name
            let order = ModeRuleStore.shared.switchOrder
            guard let index = order.firstIndex(where: { ($0.name.caseInsensitiveCompare(auto ?? "") == .orderedSame) == own }),
                  index < 9 else { return nil }
            controller.modeSwitchKey(.digit(index + 1))
            return order[index].name
        }
        if pickAfterStart {
            expect(controller.modeSwitchArmed, "a hotkey take of ordinary dictation can change mode")
            take.picked = pressDigit(own: false)
        }
        if backToAuto { take.auto = pressDigit(own: true) }
        controller.hotkeyUp()  // a tap locks the take on…
        controller.hotkeyDown()  // …and the next press ends it
        _ = waitUntil(timeout: 2) { take.events.contains("cmd:stop") }
        expect(!controller.modeSwitchArmed, "a take on its way to the engine cannot change mode")
        controller.cancel()
        return take
    }

    /// Codex review, High: a take started in a picked mode and switched back
    /// to the app's own mode sent no mode on `stop`, so the engine kept the
    /// mode from `start` (and its auto-send).
    private static func testSwitchBackToAutoRidesOnStop() {
        // One of the first two modes is not the app's own mode.
        for candidate in ModeRuleStore.shared.switchOrder.prefix(2) {
            let take = runOrderedTake(soundsOn: false, startIn: candidate, backToAuto: true)
            guard let startedIn = take.startMode() as? String else { continue }  // the app's own mode: no pick
            expect(startedIn == candidate.name, "the take starts in the picked mode")
            expect(take.auto != nil && take.auto != startedIn, "the app's own mode is another mode (\(take.auto ?? "nil"))")
            let stopMode = take.command("stop", last: true)?["mode"]
            expect(stopMode as? String == take.auto,
                   "switching back sends the app's own mode on stop (got \(String(describing: stopMode)))")
            return
        }
        expect(false, "the packaged modes give a mode other than the app's own to start in")
    }

    /// A mode chosen while the key is held rides on `stop`, once; a take with
    /// no choice sends no mode, so the engine resolves it as always.
    private static func testModePickRidesOnStop() {
        let picked = runOrderedTake(soundsOn: false, pickAfterStart: true)
        let stopMode = picked.command("stop", last: true)?["mode"]
        expect(picked.picked != nil, "the packaged modes give a mode other than the app's own")
        expect(stopMode as? String == picked.picked,
               "the chosen mode is sent on stop (got \(String(describing: stopMode)) for \(picked.picked ?? "nil"))")
        expect(!(picked.startMode() is String), "a pick made after the start is not on the start command")
        let plain = runOrderedTake(soundsOn: false)
        let plainStop = plain.command("stop", last: true)
        expect(plainStop != nil && plainStop?["mode"] == nil, "a take nobody switched sends no mode on stop")
        expect(plain.startMode() is NSNull, "the start command leaves the mode to the engine")
    }

    private static func testReleaseCueOrder() {
        testModePickRidesOnStop()
        testSwitchBackToAutoRidesOnStop()
        let events = runOrderedTake(soundsOn: true).events
        func index(_ name: String) -> Int? { events.firstIndex(of: name) }
        expect(index("cmd:warm") != nil && index("cmd:start") != nil && index("capture.start") != nil,
               "the take warmed, started and opened the microphone (got \(events))")
        if let warm = index("cmd:warm"), let start = index("cmd:start"), let open = index("capture.start") {
            expect(warm < start && start < open, "warm reaches the engine before the microphone opens (got \(events))")
        }
        if let cue = index("cue:prestop"), let stop = index("capture.stop") {
            expect(cue < stop, "the release cue fires before capture stops (got \(events))")
            expect(stop == cue + 1, "nothing runs between the release cue and capture.stop (got \(events))")
        } else {
            expect(false, "the take played its release cue and stopped capture (got \(events))")
        }
        expect(index("cmd:stop").map { stop in index("capture.stop").map { $0 < stop } ?? false } == true,
               "the stop command follows the drained capture")
        let quiet = runOrderedTake(soundsOn: false).events
        expect(!quiet.contains { $0.hasPrefix("cue:") }, "no cue plays with sounds off (got \(quiet))")
        expect(quiet.contains("capture.stop") && quiet.contains("cmd:stop"), "a take with sounds off still stops and finalizes")
    }
}

extension DictationController {
    /// Selftest driver: a clipboard-only take, or the menu's stop when one is running.
    func toggleFromHome() {
        if phase == .idle {
            startRecording(locked: true, delivery: .clipboardOnly)
        } else {
            toggleFromMenu()
        }
    }
}
#endif
