import AppKit
import ApplicationServices
import Foundation

/// Counts how often someone overrides to the same mode in the same app, so
/// Velora can offer to make it a rule. The counts live in UserDefaults; they
/// hold a bundle id and a mode name, never anything dictated.
///
///   override A in app X, 2nd time ──▶ offer "Always use A in X?"
///   chose B in X                  ──▶ A's count in X starts over
///   declined twice                ──▶ no more offers for A in X
///   accepted                      ──▶ the count is gone; the rule exists
struct RuleOfferLedger {
    static let overridesBeforeOffer = 2
    static let declinesBeforeSilence = 2
    private static let key = "ruleOfferLedger.v1"

    private struct Entry: Codable {
        var overrides = 0
        var declines = 0
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key),
              let table = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return table
    }

    private func save(_ table: [String: Entry]) {
        // Bounded: one entry per app and mode someone overrode, newest last.
        var table = table
        if table.count > 200 {
            for key in table.keys.sorted().prefix(table.count - 200) { table[key] = nil }
        }
        defaults.set(try? JSONEncoder().encode(table), forKey: Self.key)
    }

    private static func key(_ bundleID: String, _ mode: String) -> String {
        bundleID.lowercased() + "\u{1F}" + mode.lowercased()
    }

    /// Notes one override of `mode` in `bundleID`. True when the offer is due.
    @discardableResult
    func recordOverride(bundleID: String, mode: String) -> Bool {
        var table = load()
        let mine = Self.key(bundleID, mode)
        let prefix = bundleID.lowercased() + "\u{1F}"
        // A different mode chosen in this app ends the other modes' streaks.
        for other in table.keys where other.hasPrefix(prefix) && other != mine {
            table[other] = nil
        }
        var entry = table[mine] ?? Entry()
        entry.overrides += 1
        table[mine] = entry
        save(table)
        return entry.overrides >= Self.overridesBeforeOffer
            && entry.declines < Self.declinesBeforeSilence
    }

    func recordDeclined(bundleID: String, mode: String) {
        var table = load()
        let mine = Self.key(bundleID, mode)
        var entry = table[mine] ?? Entry()
        entry.declines += 1
        table[mine] = entry
        save(table)
    }

    func recordAccepted(bundleID: String) {
        var table = load()
        let prefix = bundleID.lowercased() + "\u{1F}"
        for key in table.keys where key.hasPrefix(prefix) { table[key] = nil }
        save(table)
    }
}

/// Writes "this app always uses that mode" into the mode files.
enum ModeRuleWriter {
    /// Adds `bundleID` to the `apps` of `modeName`'s file and removes it from
    /// every other mode's, so the app has exactly one mode. Every file is
    /// decoded and validated first; if any is malformed or unwritable nothing
    /// is changed. Each write is atomic. False when it refused.
    static func assign(bundleID: String, toMode modeName: String, in directory: URL) -> Bool {
        let manager = FileManager.default
        guard !bundleID.isEmpty,
              let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return false }
        let target = bundleID.lowercased()
        var writes: [(URL, Data)] = []
        var foundTarget = false
        for url in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.path < $1.path }) {
            guard let data = try? Data(contentsOf: url),
                  data.count <= ModeRecipeDocument.maximumBytes,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["format"] == nil, object["version"] == nil, object["mode"] == nil,
                  var mode = try? ModeRecipeDocument.decode(data, preservingAssignments: true)
            else { continue }  // not a mode file; leave it alone
            let isTarget = mode.name.caseInsensitiveCompare(modeName) == .orderedSame
            let has = mode.apps.contains { $0.lowercased() == target }
            if isTarget {
                foundTarget = true
                guard !has else { continue }
                mode.apps.append(bundleID)
            } else if has {
                mode.apps.removeAll { $0.lowercased() == target }
            } else {
                continue
            }
            guard let payload = try? ModeRecipeDocument.payload(mode),
                  let bytes = try? JSONSerialization.data(
                    withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                  (try? ModeRecipeDocument.decode(bytes, preservingAssignments: true)) != nil
            else { return false }
            writes.append((url, bytes))
        }
        guard foundTarget else { return false }
        for (url, bytes) in writes {
            do { try bytes.write(to: url, options: .atomic) } catch { return false }
        }
        return true
    }
}

/// Where Tab, the digits and ↵/Esc take a pick on the HUD.
enum ModeSwitchKeys {
    /// The mode `key` selects from `order`, given the one now chosen.
    /// Tab moves forward and wraps; ⇧Tab moves back and wraps; a digit jumps
    /// to that place (nil past the end of the list).
    static func target(for key: HUDKey, order: [ModeChoice], current: String?) -> ModeChoice? {
        guard !order.isEmpty else { return nil }
        let index = current.flatMap { name in
            order.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        switch key {
        case .tab(let reverse):
            guard let index else { return reverse ? order.last : order.first }
            let step = reverse ? order.count - 1 : 1
            return order[(index + step) % order.count]
        case .digit(let number):
            return order.indices.contains(number - 1) ? order[number - 1] : nil
        }
    }
}

// MARK: - State the controller keeps between dictations

/// The five seconds after an insertion in which hovering the pill offers
/// "Retry in…".
struct RetryWindow {
    static let duration: TimeInterval = 5

    let session: String
    let bundleID: String?
    let appName: String?
    /// Exactly the text that went into the field.
    let inserted: String
    /// The mode it ran in.
    let mode: String?
    let expires: Date
    /// Keys and clicks seen when the text went in; hovering offers Retry only
    /// while this still matches.
    let inputBaseline: UInt64
    /// The field the text went into, read when the text went in.
    var element: AXUIElement?
    /// Where in that field the text sits, read while nothing had been typed
    /// or clicked since. Retry replaces this range and no other; nil copies.
    var anchor: NSRange?

    func isOpen(at now: Date) -> Bool { now < expires }

    /// The pill can carry the strip from these states only: hidden, the
    /// "Inserted" flash, or idle. Over an offer, a notice or an error the
    /// strip stays shut and Tab belongs to the app.
    static func canCarryStrip(over state: HUDState) -> Bool {
        state.isHidden || state == .inserted || state == .standby
    }
}

/// A retry on its way through the engine.
struct PendingRetry {
    let historyID: Int64
    let window: RetryWindow
    let mode: String
}

/// "Always use <Mode> in <App>?" waiting for an answer.
struct RuleOffer: Equatable {
    let bundleID: String
    let appName: String
    let mode: String
}

/// Everything the controller remembers about the mode of the take in front of
/// it and the ones just behind it.
struct ModeSwitchState {
    /// The mode this take gets with nobody choosing, and the site that chose it.
    var autoMode: String?
    var autoSite: String?
    /// A pick for THIS dictation only: made on the strip while recording, or
    /// by a mode's own shortcut. Cleared when the take ends.
    var override: String?
    /// True once this take's mode was named to the engine at its start or
    /// changed on the strip. From then on `stop` names the mode it ends in.
    var named = false
    /// A pick made on the idle pill; the next dictation takes it.
    var pendingPick: String?
    /// What the chip said before the language suffix and a model fallback.
    var routeSuffix: String?
    var routeFallback = false
    /// What was captured at the start of this take ("app", "selection", "clipboard").
    var captured: Set<String> = []
    var stripClose: DispatchWorkItem?
    var stripHovered = false
    var retry: RetryWindow?
    var pendingRetry: PendingRetry?
    var offer: RuleOffer?

    var effective: String? { override ?? autoMode }

    /// The mode `stop` names. Switching back to the app's own mode clears
    /// `override`, but the engine still holds the mode the take started in,
    /// so the mode the take ends in is always sent once one was named.
    var stopMode: String? { named ? effective : nil }

    /// Whether a final cleaned in `reported` may press Send for its mode. A
    /// take whose mode was picked sends only when the engine ran the mode the
    /// take ended in: switching away from an auto-send mode never sends.
    func modeAutoSends(reported: String?, choice: (String?) -> ModeChoice?) -> Bool {
        guard let ran = choice(reported), ran.autoSend else { return false }
        guard named else { return true }
        return choice(effective)?.name == ran.name
    }

    /// Forgets the one-dictation state. Called when a take starts and when it ends.
    mutating func endTake() {
        override = nil
        named = false
        routeSuffix = nil
        routeFallback = false
        captured = []
    }
}
