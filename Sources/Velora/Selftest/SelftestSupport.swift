// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import Foundation

/// Fixtures every suite shares: scratch directories and defaults that the
/// run removes when the tests end, a check that prints both values, and an
/// explicit run-loop settle.
extension Selftest {
    /// This run's scratch files. `run()` removes it after the last test, so
    /// a test needs no `defer` of its own; a killed run leaves it in $TMPDIR.
    static let scratchRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("velora-selftest-\(UUID().uuidString)", isDirectory: true)

    /// A fresh, existing directory under `scratchRoot`.
    ///
    ///     scratchDirectory("history") → $TMPDIR/velora-selftest-<run>/history-<uuid>/
    static func scratchDirectory(_ label: String) -> URL {
        let url = scratchRoot.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A path named `name` in a fresh `scratchDirectory`; the file is not created.
    ///
    ///     scratchFile("history", "history.sqlite3") → …/history-<uuid>/history.sqlite3
    static func scratchFile(_ label: String, _ name: String) -> URL {
        scratchDirectory(label).appendingPathComponent(name)
    }

    /// A scratch UserDefaults domain named by absolute path, so its plist
    /// lives under `scratchRoot`. A named domain lands in
    /// ~/Library/Preferences, and cfprefsd rewrites an emptied domain's file
    /// there seconds after removePersistentDomain, even if the test deleted it.
    ///
    ///     scratchDomain("legacy") → $TMPDIR/velora-selftest-<run>/prefs/legacy.<uuid>
    static func scratchDomain(_ label: String) -> String {
        let directory = scratchRoot.appendingPathComponent("prefs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(label).\(UUID().uuidString)").path
    }

    /// Defaults on a fresh `scratchDomain`.
    static func scratchDefaults(_ label: String) -> UserDefaults {
        UserDefaults(suiteName: scratchDomain(label))!
    }

    static func removeScratchDomain(_ name: String) {
        UserDefaults.standard.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(atPath: "\(name).plist")
    }

    static func removeScratchRoot() {
        try? FileManager.default.removeItem(at: scratchRoot)
    }

    /// `expect(actual == expected)` that prints both values when it fails.
    static func expectEqual<T: Equatable>(
        _ actual: T, _ expected: T, _ message: String,
        file: String = #fileID, line: Int = #line
    ) {
        expect(actual == expected,
               actual == expected ? message : "\(message) (got \(actual), want \(expected))",
               file: file, line: line)
    }

    /// One check per row, `transform(input) == expected`, labelled
    /// "label: input".
    ///
    ///     expectTable("edit distance", [(("kitten", "sitting"), 3)]) { editDistance($0.0, $0.1) }
    static func expectTable<Input, Output: Equatable>(
        _ label: String, _ rows: [(Input, Output)],
        file: String = #fileID, line: Int = #line,
        _ transform: (Input) -> Output
    ) {
        for (input, expected) in rows {
            expectEqual(transform(input), expected, "\(label): \(input)", file: file, line: line)
        }
    }

    /// Pumps the main run loop for a fixed time, for AppKit or SwiftUI work
    /// with nothing to observe. Prefer `waitUntil` with a condition.
    static func settle(_ seconds: TimeInterval) {
        waitUntil(timeout: seconds) { false }
    }
}
#endif
