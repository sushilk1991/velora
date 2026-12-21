import AppKit
import Foundation

/// The pasteboard changes Velora itself made (the paste, the restore after
/// it, a copy on failure, a retry's copy), so the clipboard watcher can tell
/// them from the user's copies. A write is noted by its resulting change
/// count: a later change by anything else carries a higher count and counts.
///
///     user copies "x"  ──▶ stamped        Velora pastes   ──▶ own, not stamped
///                                         Velora restores ──▶ own, not stamped
enum OwnPasteboardWrites {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    /// Call right after a write; records the pasteboard's resulting count.
    static func note(_ pasteboard: NSPasteboard) {
        lock.lock()
        counts[pasteboard.name.rawValue] = pasteboard.changeCount
        lock.unlock()
    }

    static func isOwn(count: Int, on pasteboard: NSPasteboard) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return counts[pasteboard.name.rawValue] == count
    }
}

/// Notes WHEN the general pasteboard last changed, never what it holds: the
/// change count is a plain integer, so watching it reads no clipboard text.
/// Changes Velora made itself do not count (`OwnPasteboardWrites`).
final class ClipboardChangeWatcher {
    private let pasteboard: NSPasteboard
    private let now: () -> Date
    private var lastCount: Int
    private var timer: Timer?
    private(set) var changedAt: Date?

    init(pasteboard: NSPasteboard = .general, now: @escaping () -> Date = Date.init) {
        self.pasteboard = pasteboard
        self.now = now
        lastCount = pasteboard.changeCount
    }

    deinit { timer?.invalidate() }

    /// Polls twice a second while some mode wants the clipboard, and not at
    /// all otherwise. Off, the last change time is forgotten so a stale one
    /// can never pass as fresh.
    var isRunning: Bool { timer != nil }

    func setRunning(_ running: Bool) {
        guard running != isRunning else { return }
        if running {
            lastCount = pasteboard.changeCount
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
            timer.tolerance = 0.25
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
            changedAt = nil
        }
    }

    /// Compares the change count with the last poll.
    func poll() {
        let count = pasteboard.changeCount
        guard count != lastCount else { return }
        lastCount = count
        if OwnPasteboardWrites.isOwn(count: count, on: pasteboard) { return }
        changedAt = now()
    }

    /// True when the clipboard changed no more than `seconds` ago. Polls first,
    /// so a copy made between ticks still counts. A watcher that is not
    /// running never saw what came before, so it says no.
    func changed(within seconds: TimeInterval) -> Bool {
        guard isRunning else { return false }
        poll()
        guard let changedAt else { return false }
        return now().timeIntervalSince(changedAt) <= seconds
    }
}

/// What a dictation tells the engine about its surroundings beyond the app:
/// the page address, the selected text, and the text just copied. Each goes
/// only to a mode that asks for it, and the selection and clipboard never
/// leave this Mac unless that mode's cleanup runs on a backend the user chose.
enum DictationContextCapture {
    static let maxCharacters = 2_000
    /// A clipboard older than this is not what the user is talking about.
    static let clipboardFreshness: TimeInterval = 3
    /// Items a password manager or Velora itself marks as not for reading.
    static let unreadableTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
    ]

    struct Capture: Equatable {
        var url: String?
        var selection: String?
        var clipboard: String?

        /// The wire fields, merged into `start.context`.
        var payload: [String: String] {
            var fields: [String: String] = [:]
            if let url { fields["url"] = url }
            if let selection { fields["selection"] = selection }
            if let clipboard { fields["clipboard"] = clipboard }
            return fields
        }

        /// What reached the HUD's badges: only what was captured AND the mode
        /// asks for (nothing else is ever captured).
        var captured: Set<String> {
            var set: Set<String> = []
            if selection != nil { set.insert("selection") }
            if clipboard != nil { set.insert("clipboard") }
            return set
        }
    }

    /// Reads what `mode` wants, once, at the start of a take.
    ///
    ///   url        always, when the front app is a browser on a web page
    ///   selection  only when the mode has `contextSelection`, trimmed to 2,000
    ///   clipboard  only when the mode has `contextClipboard` AND the clipboard
    ///              changed in the last 3 s AND it is not concealed/transient
    static func capture(
        mode: ModeChoice?,
        pageURL: URL?,
        selection: () -> String?,
        watcher: ClipboardChangeWatcher,
        pasteboard: NSPasteboard = .general
    ) -> Capture {
        var result = Capture()
        result.url = pageURL?.absoluteString
        if mode?.contextSelection == true {
            result.selection = bounded(selection())
        }
        if mode?.contextClipboard == true,
           watcher.changed(within: clipboardFreshness),
           clipboardIsReadable(pasteboard) {
            result.clipboard = bounded(pasteboard.string(forType: .string))
        }
        return result
    }

    /// True when the pasteboard's current item is plain readable text rather
    /// than a secret. Reads type names only, not contents.
    static func clipboardIsReadable(_ pasteboard: NSPasteboard) -> Bool {
        let types = (pasteboard.types ?? []).map(\.rawValue)
        guard types.contains(NSPasteboard.PasteboardType.string.rawValue) else { return false }
        return unreadableTypes.isDisjoint(with: types)
    }

    /// Non-blank text cut to the wire limit.
    static func bounded(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return text.count <= maxCharacters ? text : String(text.prefix(maxCharacters))
    }
}

/// Selecting, and proving it selected, the text Velora just inserted, so a
/// retry in another mode can replace exactly that and nothing else.
enum InsertedSpan {
    enum Verdict: Equatable {
        /// The inserted text still sits where it went in, at this UTF-16 range.
        case replace(NSRange)
        case copy(Reason)
    }

    enum Reason: String, Equatable {
        case focusMoved
        case fieldChanged
        /// Where the text went in was never established.
        case unanchored
        case unreadable
    }

    /// Where `inserted` sits in the field it just went into, read before any
    /// key or click. The text that ends at the caret (whitespace after it
    /// allowed) is the insertion; without a caret, a single occurrence is.
    /// Nil when neither says where it is. Pure.
    static func anchor(fieldValue: String?, caret: NSRange?, inserted: String) -> NSRange? {
        guard let fieldValue, !inserted.isEmpty else { return nil }
        let field = fieldValue as NSString
        if let caret, caret.length == 0, caret.location >= 0, caret.location <= field.length {
            let before = field.range(
                of: inserted, options: .backwards,
                range: NSRange(location: 0, length: caret.location))
            if before.location != NSNotFound {
                let end = before.location + before.length
                let gap = field.substring(with: NSRange(location: end, length: caret.location - end))
                if gap.allSatisfy(\.isWhitespace) { return before }
            }
        }
        let first = field.range(of: inserted)
        guard first.location != NSNotFound else { return nil }
        let afterFirst = first.location + first.length
        let rest = field.range(
            of: inserted, options: [],
            range: NSRange(location: afterFirst, length: field.length - afterFirst))
        return rest.location == NSNotFound ? first : nil
    }

    /// Decides from what the field holds now. The text is replaced only where
    /// it went in (`anchor`) and only while that range still holds exactly it.
    /// The field is never searched: after an edit, the same words elsewhere
    /// are the user's own. Pure, so the rules are tested without an app.
    static func verdict(
        targetBundleID: String?, frontBundleID: String?, sameField: Bool,
        fieldValue: String?, inserted: String, anchor: NSRange?
    ) -> Verdict {
        guard let targetBundleID, targetBundleID == frontBundleID, sameField else {
            return .copy(.focusMoved)
        }
        guard let fieldValue else { return .copy(.unreadable) }
        guard !inserted.isEmpty else { return .copy(.fieldChanged) }
        guard let anchor else { return .copy(.unanchored) }
        let field = fieldValue as NSString
        guard anchor.location >= 0, anchor.length == (inserted as NSString).length,
              anchor.location + anchor.length <= field.length,
              field.substring(with: anchor) == inserted
        else { return .copy(.fieldChanged) }
        return .replace(anchor)
    }

    /// Selects `range` in `element`. The caller proves the selection landed.
    static func select(_ range: NSRange, in element: AXUIElement) -> Bool {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }
}
