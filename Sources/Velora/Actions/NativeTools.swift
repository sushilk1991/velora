import AppKit
import ApplicationServices
import EventKit
import Foundation
import PDFKit

/// The steps that need no window: settings, tabs, files, notes, calendar,
/// shell. Each does its one thing through the shortest supported road and
/// says what happened.
enum NativeTools {
    static func run(_ step: ActionStep, shellAccess: Bool,
                    isCancelled: @escaping () -> Bool) -> ActionToolResult {
        switch step {
        case .system(let action, let value):
            return result(NativeSystemHands.systemControl(action: action, value: value))
        case .window(let action, let target):
            let done = NativeSystemHands.windowControl(action: action, target: target)
            return ActionToolResult(ok: done.ok, detail: done.detail,
                                    output: done.ok && action == "list" ? done.detail : nil)
        case .scroll(let direction, let amount):
            return NativeSystemHands.scroll(direction: direction, amount: amount)
                ? .done("scrolled") : .failed("could not scroll")
        case .browser(let action, let target):
            return result(NativeSystemHands.browserControl(action: action, target: target, browser: nil))
        case .clipboardWrite(let text):
            return result(NativeSystemHands.clipboard(action: "write", text: text))
        case .clipboardRead:
            let read = NativeSystemHands.clipboard(action: "read", text: nil)
            return ActionToolResult(ok: read.ok, detail: read.detail, output: read.ok ? read.detail : nil)
        case .answer(_, let info?):
            let text = NativeSystemHands.systemInfo(what: info)
            return .done(text, output: text)
        case .findFiles(let query, let directory):
            return result(NativeSystemHands.findFiles(query: query, directory: directory))
        case .readDocument:
            return readDocument()
        case .finder(let command):
            return finder(command)
        case .note(let title, let body, let append):
            return note(title: title, body: body, append: append)
        case .reminder(let title, let due, let list):
            return reminder(title: title, due: due, list: list)
        case .event(let title, let start, let end):
            return addEvent(title: title, start: start, end: end)
        case .calendar(let day):
            return events(on: day)
        case .runCommand(let command, let cwd):
            guard shellAccess else { return .failed(shellOff) }
            return result(NativeSystemHands.runShellCommand(
                command: command, cwd: cwd, isCancelled: isCancelled))
        case .codingAgent(let action, let agent, let path, let prompt):
            guard shellAccess else { return .failed(shellOff) }
            return result(NativeSystemHands.codingAgent(
                action: action, agent: agent, path: path, prompt: prompt))
        default:
            return .failed("this step needs a window")
        }
    }

    private static let shellOff = "shell commands are off; turn them on in Settings → Advanced"

    private static func result(_ done: (ok: Bool, detail: String)) -> ActionToolResult {
        ActionToolResult(ok: done.ok, detail: done.detail)
    }

    private static func result(_ done: (ok: Bool, detail: String, answer: String?)) -> ActionToolResult {
        ActionToolResult(ok: done.ok, detail: done.detail, output: done.answer)
    }

    // MARK: Documents

    /// The text of the file open in the front window. The window names its
    /// file (`AXDocument`), so nothing is asked of the app itself.
    private static func readDocument() -> ActionToolResult {
        let app = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
        guard let app else { return .failed("no app is in front") }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let window = ScreenContext.axElement(element, kAXFocusedWindowAttribute),
              let address = ScreenContext.axString(window, kAXDocumentAttribute),
              let url = URL(string: address), url.isFileURL else {
            return .failed("the front window has no file")
        }
        guard let text = text(of: url), !text.isEmpty else {
            return .failed("\(url.lastPathComponent) has no text")
        }
        return .done("read \(url.lastPathComponent)", output: "\(url.lastPathComponent)\n\(text)")
    }

    private static let documentBytes = 20_000_000

    static func text(of url: URL) -> String? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= documentBytes else { return nil }
        switch url.pathExtension.lowercased() {
        case "pdf":
            guard let document = PDFDocument(url: url) else { return nil }
            return (0..<document.pageCount).lazy
                .compactMap { document.page(at: $0)?.string }.joined(separator: "\n\n")
        case "rtf", "rtfd", "doc", "docx", "odt":
            // The HTML importer needs the main thread and the network; these
            // do not, so HTML is read as plain text below.
            return try? NSAttributedString(url: url, options: [:], documentAttributes: nil).string
        default:
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    // MARK: Finder

    private static func finder(_ command: ActionFinderCommand) -> ActionToolResult {
        let files = FileManager.default
        do {
            switch command {
            case .selection:
                guard let paths = script("""
                    tell application "Finder"
                        set out to ""
                        repeat with f in (get selection)
                            set out to out & POSIX path of (f as alias) & linefeed
                        end repeat
                        if out is "" then set out to POSIX path of (insertion location as alias)
                        return out
                    end tell
                    """) else { return .failed("Finder did not answer") }
                return .done("read the selection", output: paths)
            case .rename(let path, let name):
                let folder = (path as NSString).deletingLastPathComponent
                try files.moveItem(atPath: path, toPath: (folder as NSString).appendingPathComponent(name))
                return .done("renamed to \(name)")
            case .move(let path, let to):
                var isFolder: ObjCBool = false
                guard files.fileExists(atPath: to, isDirectory: &isFolder), isFolder.boolValue else {
                    return .failed("there is no folder \(to)")
                }
                let name = (path as NSString).lastPathComponent
                try files.moveItem(atPath: path, toPath: (to as NSString).appendingPathComponent(name))
                return .done("moved to \(to)")
            case .newFolder(let path, let name):
                try files.createDirectory(
                    atPath: (path as NSString).appendingPathComponent(name),
                    withIntermediateDirectories: false)
                return .done("made \(name)")
            case .trash(let path):
                try files.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                return .done("moved to the Trash")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: Notes and Reminders

    private static func note(title: String, body: String, append: Bool) -> ActionToolResult {
        let html = body.components(separatedBy: "\n")
            .map { "<div>\($0.isEmpty ? "<br>" : escaped($0))</div>" }.joined()
        guard append else {
            return script("""
                on run argv
                    set theBody to item 1 of argv
                    tell application "Notes"
                        make new note with properties {body:theBody}
                        activate
                    end tell
                    return "ok"
                end run
                """, ["<div><h1>\(escaped(title))</h1></div>" + html]) == nil
                ? .failed("Notes did not take the note") : .done("made the note")
        }
        let answer = script("""
            on run argv
                set theTitle to item 1 of argv
                set theText to item 2 of argv
                tell application "Notes"
                    set found to (notes whose name is theTitle)
                    if found is {} then set found to (notes whose name contains theTitle)
                    if found is {} then return "none"
                    set theNote to item 1 of found
                    set body of theNote to (body of theNote) & theText
                    show theNote
                end tell
                return "ok"
            end run
            """, [title, html])
        if answer == "none" { return .failed("there is no note called “\(title)”") }
        return answer == nil ? .failed("Notes did not take the text") : .done("added to the note")
    }

    private static func reminder(title: String, due: Date?, list: String?) -> ActionToolResult {
        // Seconds from now: a date written out would be read back in whatever
        // format this Mac uses.
        let seconds = due.map { String(Int($0.timeIntervalSinceNow)) } ?? ""
        let answer = script("""
            on run argv
                set {theTitle, theDelay, theList} to argv
                tell application "Reminders"
                    set target to default list
                    if theList is not "" then
                        if not (exists list theList) then return "none"
                        set target to list theList
                    end if
                    tell target
                        if theDelay is "" then
                            make new reminder with properties {name:theTitle}
                        else
                            make new reminder with properties {name:theTitle, remind me date:((current date) + (theDelay as integer))}
                        end if
                    end tell
                end tell
                return "ok"
            end run
            """, [title, seconds, list ?? ""])
        if answer == "none" { return .failed("there is no list called “\(list ?? "")”") }
        return answer == nil ? .failed("Reminders did not take it") : .done("added the reminder")
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Runs AppleScript with its data as arguments, never pasted into the
    /// source, so no text can become code. Nil when it fails.
    private static func script(_ source: String, _ arguments: [String] = []) -> String? {
        let run = NativeSystemHands.runSubprocess(
            executable: "/usr/bin/osascript", arguments: ["-e", source] + arguments,
            cwd: nil, timeoutSeconds: 20)
        guard run.exitCode == 0 else {
            veloraLog("Velora: action script failed (\(run.exitCode))")
            return nil
        }
        return run.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Calendar

    private static let calendars = EKEventStore()

    private static func calendarAllowed() -> Bool {
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { return true }
        let answered = DispatchSemaphore(value: 0)
        var granted = false
        calendars.requestFullAccessToEvents { ok, _ in
            granted = ok
            answered.signal()
        }
        _ = answered.wait(timeout: .now() + 30)
        return granted
    }

    private static func events(on day: Date) -> ActionToolResult {
        guard calendarAllowed() else { return .failed("Velora has no access to your calendar") }
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let found = calendars.events(matching: calendars.predicateForEvents(
            withStart: start, end: end, calendars: nil))
        let clock = DateFormatter()
        clock.timeStyle = .short
        let lines = found.sorted { $0.startDate < $1.startDate }.prefix(40).map { event in
            (event.isAllDay ? "All day" : "\(clock.string(from: event.startDate))–\(clock.string(from: event.endDate))")
                + "  \(event.title ?? "Untitled")" + (event.location.map { $0.isEmpty ? "" : " (\($0))" } ?? "")
        }
        return .done("read the calendar",
                     output: lines.isEmpty ? "Nothing on the calendar" : lines.joined(separator: "\n"))
    }

    private static func addEvent(title: String, start: Date, end: Date) -> ActionToolResult {
        guard calendarAllowed() else { return .failed("Velora has no access to your calendar") }
        let event = EKEvent(eventStore: calendars)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.calendar = calendars.defaultCalendarForNewEvents
        do { try calendars.save(event, span: .thisEvent) } catch {
            return .failed(error.localizedDescription)
        }
        return .done("added the event")
    }
}
