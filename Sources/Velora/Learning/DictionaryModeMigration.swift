import Foundation

/// Moves the words and rules that mode files carry (`vocabulary`,
/// `replacements`) into the Dictionary, as entries scoped to that mode.
///
/// Nothing is lost on the way: a mode file changes only after the Dictionary
/// has saved and projected its copy, a file that changed since it was read is
/// left alone, and anything the Dictionary cannot hold (a replacement longer
/// than 60 characters, a phrase that clashes with a different entry) stays in
/// its mode file, which the engine still reads. The run is repeatable; the
/// marker only stops it once every file was handled.
enum DictionaryModeMigration {
    struct Outcome: Equatable {
        /// Words and rules removed from mode files after the Dictionary held them.
        var moved = 0
        /// Mode files rewritten.
        var filesRewritten = 0
        /// False when a save failed or a file changed underneath: the marker
        /// stays unwritten and the next launch tries again.
        var complete = true
        var skippedBecauseDone = false
    }

    @discardableResult
    static func run(repository: DictionaryRepository, modesDirectory: URL, markerURL: URL) -> Outcome {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: markerURL.path) else {
            return Outcome(skippedBecauseDone: true)
        }
        var outcome = Outcome()
        if fileManager.fileExists(atPath: modesDirectory.path) {
            guard let files = try? fileManager.contentsOfDirectory(
                at: modesDirectory, includingPropertiesForKeys: nil) else {
                return Outcome(complete: false)
            }
            for url in files where url.pathExtension == "json" {
                switch migrate(url, into: repository) {
                case .nothing: break
                case .moved(let count):
                    outcome.moved += count
                    outcome.filesRewritten += 1
                case .retryLater: outcome.complete = false
                }
            }
        }
        if outcome.filesRewritten > 0 {
            NotificationCenter.default.post(name: .veloraModesChanged, object: nil)
        }
        if outcome.complete {
            do {
                try fileManager.createDirectory(
                    at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                try Data("1".utf8).write(to: markerURL, options: .atomic)
            } catch {
                NSLog("Velora: could not record the mode dictionary migration: \(error)")
            }
        }
        return outcome
    }

    private enum FileResult {
        case nothing
        case moved(Int)
        case retryLater
    }

    /// The file as read: which file it is (a replace makes a new one) and
    /// when its bytes last changed.
    private struct Stamp: Equatable {
        let identifier: NSObject?
        let modified: Date?

        init?(_ url: URL) {
            guard let values = try? URL(fileURLWithPath: url.path).resourceValues(
                forKeys: [.fileResourceIdentifierKey, .contentModificationDateKey])
            else { return nil }
            identifier = values.fileResourceIdentifier as? NSObject
            modified = values.contentModificationDate
        }
    }

    private static func migrate(_ url: URL, into repository: DictionaryRepository) -> FileResult {
        let stamp = Stamp(url)
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["format"] == nil, object["version"] == nil, object["mode"] == nil,
              let mode = try? ModeRecipeDocument.decode(data, preservingAssignments: true),
              !mode.vocabulary.isEmpty || !mode.replacements.isEmpty
        else { return .nothing }

        let drafts =
            mode.vocabulary.map { ScopedDictionaryDraft(mode: mode.name, writeAs: $0, heardAs: nil) }
            + mode.replacements.map {
                ScopedDictionaryDraft(mode: mode.name, writeAs: $0.value, heardAs: $0.key)
            }
        let held: Set<Int>
        do { held = try repository.ensureScoped(drafts) } catch {
            NSLog("Velora: mode words stay in \(url.lastPathComponent): \(error.localizedDescription)")
            return .retryLater
        }
        guard !held.isEmpty else { return .nothing }

        var rewritten = mode
        rewritten.vocabulary = mode.vocabulary.enumerated()
            .filter { !held.contains($0.offset) }.map { $0.element }
        rewritten.replacements = mode.replacements.enumerated()
            .filter { !held.contains(mode.vocabulary.count + $0.offset) }.map { $0.element }

        // Another app (or the Modes editor) may have saved since the read.
        guard let stamp, Stamp(url) == stamp, (try? Data(contentsOf: url)) == data else {
            return .retryLater
        }
        do {
            let payload = try ModeRecipeDocument.payload(rewritten)
            let updated = try JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            // Never write a file Velora could not read back.
            _ = try ModeRecipeDocument.decode(updated, preservingAssignments: true)
            try updated.write(to: url, options: .atomic)
        } catch {
            NSLog("Velora: could not update \(url.lastPathComponent): \(error.localizedDescription)")
            return .retryLater
        }
        return .moved(held.count)
    }
}
