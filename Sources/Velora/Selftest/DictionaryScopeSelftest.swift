// Test harness: compiled out of the DMG build (VELORA_DISTRIBUTION; see
// main.swift). Production code must not reference anything in Selftest/.
#if !VELORA_DISTRIBUTION
import AppKit
import Foundation
import SwiftUI

/// Mode-scoped Dictionary entries: identity and merge, what a Velora from
/// before scopes still reads, projection into config.json, the move of mode
/// files' own words into the Dictionary, mode rename, and the live tester.
extension Selftest {
    static func testDictionaryScopes() {
        testScopedEntryIdentityAndMerge()
        testScopedEncodingForOlderClients()
        testScopedProjectionAndAudit()
        testModeFileMigration()
        testModeRenameMovesScope()
        testScopeDisplayAndFilter()
        testDictionaryTester()
    }

    // MARK: - Fixtures

    private struct ScopeFixture {
        let directory: URL
        var state: URL { directory.appendingPathComponent("dictionary_sync.json") }
        var config: URL { directory.appendingPathComponent("config.json") }
        var learned: URL { directory.appendingPathComponent("learned.json") }
        var auto: URL { directory.appendingPathComponent("auto_learned.json") }
        var modes: URL { directory.appendingPathComponent("modes", isDirectory: true) }
        var marker: URL { directory.appendingPathComponent("dictionary_modes_migrated") }

        init() {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("velora-scopes-\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: modes, withIntermediateDirectories: true)
        }

        func repository(
            stateURL: URL? = nil,
            now: @escaping () -> Date = { Date(timeIntervalSince1970: 100) },
            reload: @escaping () -> Void = {}
        ) -> DictionaryRepository {
            DictionaryRepository(
                stateURL: stateURL ?? state, configURL: config, learnedURL: learned, autoURL: auto,
                deviceID: "mac-a", now: now, reload: reload, modesDirectory: modes)
        }

        func configRoot() -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: config))) as? [String: Any] ?? [:]
        }

        func writeMode(_ stem: String, _ fields: [String: Any]) {
            try! JSONSerialization.data(
                withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
                .write(to: modes.appendingPathComponent("\(stem).json"))
        }

        func readMode(_ stem: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(
                with: Data(contentsOf: modes.appendingPathComponent("\(stem).json")))) as? [String: Any] ?? [:]
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private static func scopedEntry(
        _ writeAs: String, heard: String? = nil, mode: String?, device: String = "mac-a",
        revision: Int = 1, at seconds: TimeInterval = 100
    ) -> DictionaryEntry {
        try! DictionaryEntry.manual(
            writeAs: writeAs, heardAs: heard, mode: mode, deviceID: device,
            at: Date(timeIntervalSince1970: seconds), revision: revision)
    }

    // MARK: - Identity and merge

    private static func testScopedEntryIdentityAndMerge() {
        let everywhere = scopedEntry("Velora", heard: "valora", mode: nil)
        let inAgent = scopedEntry("Velora Agent", heard: "valora", mode: "Agent")
        let inAgentLowercase = scopedEntry("Velora Agent", heard: "valora", mode: "agent")
        let inMessage = scopedEntry("Velora", heard: "valora", mode: "Message")
        expect(everywhere.logicalKey == "manual_replacement:valora",
               "a global entry keeps the original logical key")
        expect(Set([everywhere.logicalKey, inAgent.logicalKey, inMessage.logicalKey]).count == 3,
               "the same heard phrase can exist once everywhere and once per mode")
        expect(inAgent.logicalKey == inAgentLowercase.logicalKey,
               "a mode scope is its lowercased name, so its casing never splits an entry")

        let document = DictionaryDocument(entries: [everywhere, inAgent, inMessage])
        expect(document.activeEntries.count == 3, "scoped and global entries are all active together")
        expect(DictionaryDocument(entries: [inAgent, inAgentLowercase]).entries.count == 1,
               "two spellings of one mode collapse to one scoped entry")

        // A scoped entry deleted on one Mac stays deleted after the merge; a
        // newer edit on another Mac beats nothing it did not see.
        let deleted = inAgent.deleting(deviceID: "mac-b", at: Date(timeIntervalSince1970: 200))
        let merged = document.merged(with: DictionaryDocument(entries: [deleted]))
        expect(merged.entry(id: inAgent.logicalKey)?.deleted == true
               && merged.activeEntries.count == 2,
               "a scoped tombstone merges like any other: the entry is gone, its neighbours stay")
        let revived = try! deleted.readding(writeAs: "Velora Agent", deviceID: "mac-a", at: Date(timeIntervalSince1970: 300))
        let again = merged.merged(with: DictionaryDocument(entries: [revived]))
        expect(again.entry(id: inAgent.logicalKey)?.deleted == false && again.entry(id: inAgent.logicalKey)?.mode == "Agent",
               "re-adding a scoped entry (a newer epoch) revives it in its scope")
        expect(merged.merged(with: document) == document.merged(with: merged),
               "scoped merges are commutative")

        // The 60-character limit and validation apply to scoped entries too.
        expect((try? DictionaryEntry.manual(
            writeAs: String(repeating: "x", count: 61), mode: "Agent", deviceID: "d",
            at: Date())) == nil, "a scoped word obeys the 60 character limit")
        expect((try? DictionaryEntry.manual(
            writeAs: "ok", heardAs: "bad\nphrase", mode: "Agent", deviceID: "d",
            at: Date())) == nil, "a scoped rule rejects control characters")
        expect((try? DictionaryEntry.manual(writeAs: "ok", mode: "  ", deviceID: "d", at: Date())) == nil,
               "a scope needs a mode name")

        // Learned and automatic entries are never scoped: a hand-made document
        // that says otherwise is refused whole, as any invalid entry is.
        let data = try! document.encoded()
        var object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        var scoped = object["scoped_entries"] as! [[String: Any]]
        scoped[0]["kind"] = "learned_hard"
        object["scoped_entries"] = scoped
        let forged = try! JSONSerialization.data(withJSONObject: object)
        expect((try? DictionaryDocument.decode(forged)) == nil,
               "a scoped learned entry is rejected")
        expect(try! DictionaryDocument.decode(data) == document, "a scoped document round-trips")
    }

    // MARK: - Older clients

    /// What the Velora before scopes does with a dictionary document: decode
    /// `schema_version` and `entries` (and the clear tables), validate each
    /// entry's logical key against its kind and phrase, reject the whole
    /// document on a single bad entry, and ignore any other top-level key.
    private struct PreScopeClient: Decodable {
        struct Entry: Decodable {
            let logicalKey: String
            let kind: String
            let writeAs: String
            let heardAs: String?

            enum CodingKeys: String, CodingKey {
                case logicalKey = "logical_key", kind, writeAs = "write_as", heardAs = "heard_as"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                logicalKey = try values.decode(String.self, forKey: .logicalKey)
                kind = try values.decode(String.self, forKey: .kind)
                writeAs = try values.decode(String.self, forKey: .writeAs)
                heardAs = try values.decodeIfPresent(String.self, forKey: .heardAs)
                let replacementKinds: Set<String> = ["manual_replacement", "learned_hard", "learned_soft"]
                let match = replacementKinds.contains(kind) ? (heardAs ?? "") : writeAs
                guard logicalKey == "\(kind):\(match.lowercased(with: Locale(identifier: "en_US_POSIX")))" else {
                    throw DictionaryValidationError.invalidEntry
                }
            }
        }

        let schemaVersion: Int
        let entries: [Entry]

        enum CodingKeys: String, CodingKey { case schemaVersion = "schema_version", entries }
    }

    private static func testScopedEncodingForOlderClients() {
        let global = scopedEntry("Velora", heard: "valora", mode: nil)
        let term = scopedEntry("Rex", mode: nil)
        let inAgent = scopedEntry("Claude Code", heard: "cloud code", mode: "Agent")
        let document = DictionaryDocument(entries: [global, term, inAgent])
        let data = try! document.encoded()
        let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]

        expect(root["schema_version"] as? Int == 1, "scopes keep schema version 1")
        let wireEntries = root["entries"] as! [[String: Any]]
        expect(wireEntries.count == 2 && wireEntries.allSatisfy { $0["mode"] == nil },
               "only global entries are written under entries, exactly as before")
        expect(Set(wireEntries.flatMap(\.keys)).isSubset(of: [
            "logical_key", "kind", "write_as", "heard_as", "epoch", "revision", "generation",
            "modified_at", "device_id", "deleted",
        ]), "a global entry carries no new field")
        expect((root["scoped_entries"] as? [[String: Any]])?.count == 1,
               "scoped entries sit under their own key")

        let decoder = JSONDecoder()
        let old = try? decoder.decode(PreScopeClient.self, from: data)
        expect(old?.schemaVersion == 1 && Set(old?.entries.map(\.writeAs) ?? []) == ["Velora", "Rex"],
               "a Velora from before scopes loads the document and sees the global entries")

        let plain = try! DictionaryDocument(entries: [global, term]).encoded()
        let plainRoot = try! JSONSerialization.jsonObject(with: plain) as! [String: Any]
        expect(plainRoot["scoped_entries"] == nil
               && Set(plainRoot.keys) == ["schema_version", "entries", "clear_generations", "clear_modified_at"],
               "a document with no scoped entries is shaped exactly as before")
        expect(try! DictionaryDocument.decode(plain).activeEntries.count == 2,
               "a document written before scopes loads here")
    }

    // MARK: - Projection, and the path from the Add field to the engine

    private static func testScopedProjectionAndAudit() {
        let fixture = ScopeFixture()
        try! JSONSerialization.data(withJSONObject: [
            "stt_model": "keep-me", "future_engine_key": ["nested": true],
        ]).write(to: fixture.config)
        var reloads = 0
        var stateExistedAtReload = false
        let repository = fixture.repository(
            now: { Date(timeIntervalSince1970: Double(100 + reloads)) },
            reload: {
                reloads += 1
                stateExistedAtReload = FileManager.default.fileExists(atPath: fixture.state.path)
            })
        reloads = 0

        // One word and one replacement, from the Add path to config.json.
        let word = try! repository.add(writeAs: "Rex")
        var root = fixture.configRoot()
        expect((root["vocabulary"] as? [String]) == ["Rex"] && reloads == 1 && stateExistedAtReload,
               "an added word is saved, projected into config.json, then the engine is told to reload")
        let rule = try! repository.add(writeAs: "Claude Code", heardAs: "cloud code")
        root = fixture.configRoot()
        expect((root["replacements"] as? [String: String]) == ["cloud code": "Claude Code"]
               && (root["vocabulary"] as? [String])?.contains("Claude Code") == true && reloads == 2,
               "an added rule projects its replacement and its spelling")
        try! repository.update(id: rule.id, writeAs: "Claude Code CLI", heardAs: "cloud code")
        expect((fixture.configRoot()["replacements"] as? [String: String]) == ["cloud code": "Claude Code CLI"]
               && reloads == 3, "an edited rule reaches config.json and reloads the engine")
        try! repository.remove(id: word.id)
        expect((fixture.configRoot()["vocabulary"] as? [String]) == ["Claude Code CLI"] && reloads == 4,
               "a removed word leaves config.json and reloads the engine")

        // Scoped entries go to the per-mode tables, keyed by the lowercased mode name.
        let scopedWord = try! repository.add(writeAs: "Orca", mode: "Agent")
        let scopedRule = try! repository.add(writeAs: "Claude Code", heardAs: "cloud code", mode: "Agent")
        _ = try! repository.add(writeAs: "Slack", heardAs: "slack app", mode: "Message")
        root = fixture.configRoot()
        expect((root["mode_vocabulary"] as? [String: [String]])?["agent"]?.sorted() == ["Claude Code", "Orca"]
               && (root["mode_vocabulary"] as? [String: [String]])?["message"] == ["Slack"],
               "scoped words project into mode_vocabulary under the lowercased mode name")
        expect((root["mode_replacements"] as? [String: [String: String]])?["agent"] == ["cloud code": "Claude Code"]
               && (root["mode_replacements"] as? [String: [String: String]])?["message"] == ["slack app": "Slack"],
               "scoped rules project into mode_replacements")
        expect((root["replacements"] as? [String: String]) == ["cloud code": "Claude Code CLI"]
               && !((root["vocabulary"] as? [String]) ?? []).contains("Orca"),
               "a scoped entry never leaks into the global tables, and the global rule is untouched")
        expect((root["stt_model"] as? String) == "keep-me"
               && (root["future_engine_key"] as? [String: Bool])?["nested"] == true,
               "projection preserves every other config key")

        // The same heard phrase everywhere and in a mode are two rules.
        expect(repository.rows.filter { $0.heardAs == "cloud code" }.count == 2,
               "the same heard phrase lives once everywhere and once in a mode")
        do {
            _ = try repository.add(writeAs: "Claude Code X", heardAs: "cloud code", mode: "agent")
            expect(false, "a second rule for the same phrase in the same mode is a collision")
        } catch {
            expect(error.localizedDescription.contains("Claude Code"), "the collision names the existing rule")
        }

        // Moving to another scope: the id changes, the old scope is cleared.
        try! repository.update(id: scopedWord.id, writeAs: "Orca", heardAs: nil, mode: nil)
        root = fixture.configRoot()
        expect((root["vocabulary"] as? [String])?.contains("Orca") == true
               && ((root["mode_vocabulary"] as? [String: [String]])?["agent"] ?? []) == ["Claude Code"],
               "moving a word to Everywhere takes it out of the mode's table")
        try! repository.remove(id: scopedRule.id)
        root = fixture.configRoot()
        expect((root["mode_replacements"] as? [String: [String: String]])?["agent"] == nil
               && (root["mode_vocabulary"] as? [String: [String]])?["agent"] == nil,
               "a scope that becomes empty loses its key")

        // A restart reads the same state back, scoped entries included.
        let reopened = fixture.repository()
        expect(reopened.rows.filter { $0.mode == "Message" }.count == 1
               && (fixture.configRoot()["mode_vocabulary"] as? [String: [String]])?["message"] == ["Slack"],
               "scoped entries survive a restart")
        let exported = try! reopened.exportData()
        expect(try! DictionaryDocument.decode(exported).activeEntries.contains { $0.mode == "Message" },
               "an export carries scoped entries")
        fixture.remove()
    }

    // MARK: - Words and rules from mode files

    private static func testModeFileMigration() {
        let fixture = ScopeFixture()
        let long = String(repeating: "long ", count: 20)
        fixture.writeMode("Agent", [
            "name": "Agent", "prompt": "Dictate prompts.", "formatting": "full",
            "apps": ["com.example.agent"], "sites": ["claude.ai"], "tone": "formal",
            "options": ["exact_identifiers": true], "shortcut": "ctrl+opt+a",
            "examples": [["input": "hi", "output": "Hi."]],
            "vocabulary": ["Rex", "Orca", "bad\nterm", String(repeating: "x", count: 61)],
            "replacements": ["cloud code": "Claude Code", "boiler": long],
        ])
        fixture.writeMode("Quiet", ["name": "Quiet", "prompt": "", "formatting": "light",
                                    "vocabulary": [], "replacements": [:]])
        fixture.writeMode("Recipe", ["format": "velora-mode", "version": 1,
                                     "mode": ["name": "Recipe", "prompt": "", "formatting": "full",
                                              "vocabulary": ["Wrapped"]]])
        fixture.writeMode("Odd", ["name": "Odd", "prompt": "", "formatting": "full",
                                  "mystery_field": 1, "vocabulary": ["Mystery"]])
        let quietBefore = try! Data(contentsOf: fixture.modes.appendingPathComponent("Quiet.json"))
        let oddBefore = try! Data(contentsOf: fixture.modes.appendingPathComponent("Odd.json"))
        let recipeBefore = try! Data(contentsOf: fixture.modes.appendingPathComponent("Recipe.json"))
        let agentBefore = fixture.readMode("Agent")

        var modesChanged = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .veloraModesChanged, object: nil, queue: nil) { _ in modesChanged += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        let repository = fixture.repository()
        let rows = repository.rows.filter { $0.mode == "Agent" }
        expect(Set(rows.map(\.writeAs)) == ["Rex", "Orca", "Claude Code"],
               "valid mode-file words and rules become entries scoped to that mode (got \(rows.map(\.writeAs)))")
        expect(rows.first { $0.writeAs == "Claude Code" }?.heardAs == "cloud code",
               "a mode-file replacement keeps its heard phrase")
        let agent = fixture.readMode("Agent")
        expect((agent["vocabulary"] as? [String]) == ["bad\nterm", String(repeating: "x", count: 61)]
               && (agent["replacements"] as? [String: String]) == ["boiler": long],
               "entries the Dictionary cannot hold stay in the mode file")
        var untouched = agent
        untouched["vocabulary"] = agentBefore["vocabulary"]
        untouched["replacements"] = agentBefore["replacements"]
        expect(NSDictionary(dictionary: untouched).isEqual(to: agentBefore),
               "rewriting a mode file preserves every other field")
        expect((try? Data(contentsOf: fixture.modes.appendingPathComponent("Quiet.json"))) == quietBefore
               && (try? Data(contentsOf: fixture.modes.appendingPathComponent("Odd.json"))) == oddBefore
               && (try? Data(contentsOf: fixture.modes.appendingPathComponent("Recipe.json"))) == recipeBefore,
               "files with nothing to move, wrapped recipes and files with unknown fields are left alone")
        expect(modesChanged == 1, "rewriting mode files posts modes-changed once (\(modesChanged))")
        expect(FileManager.default.fileExists(atPath: fixture.marker.path),
               "a marker records that the move ran")
        let root = fixture.configRoot()
        expect(((root["mode_vocabulary"] as? [String: [String]])?["agent"] ?? []).contains("Orca")
               && (root["mode_replacements"] as? [String: [String: String]])?["agent"] == ["cloud code": "Claude Code"],
               "moved entries are already in the engine's per-mode tables")

        // Idempotent: another launch, with and without the marker, changes nothing.
        let countBefore = repository.document.entries.count
        let second = fixture.repository()
        expect(second.document.entries.count == countBefore && modesChanged == 1,
               "a second launch with the marker moves nothing")
        try? FileManager.default.removeItem(at: fixture.marker)
        let third = fixture.repository()
        expect(third.document.entries.count == countBefore && modesChanged == 1
               && FileManager.default.fileExists(atPath: fixture.marker.path),
               "running again without the marker changes nothing and records it")

        // Quitting halfway: the Dictionary holds the entries, the file still
        // lists them. The next run removes them from the file, without duplicates.
        fixture.writeMode("Agent", agentBefore)
        try? FileManager.default.removeItem(at: fixture.marker)
        let resumed = fixture.repository()
        expect(resumed.document.entries.count == countBefore
               && (fixture.readMode("Agent")["vocabulary"] as? [String])?.count == 2,
               "a run that was cut short finishes without duplicating entries")
        fixture.remove()

        // A failed Dictionary save leaves the mode file untouched and retries later.
        let failing = ScopeFixture()
        failing.writeMode("Agent", agentBefore)
        let agentFile = try! Data(contentsOf: failing.modes.appendingPathComponent("Agent.json"))
        let blocker = failing.directory.appendingPathComponent("blocked")
        try! Data("not a directory".utf8).write(to: blocker)
        let blocked = DictionaryRepository(
            stateURL: blocker.appendingPathComponent("dictionary_sync.json"),
            configURL: failing.config, learnedURL: failing.learned, autoURL: failing.auto,
            deviceID: "mac-a", modesDirectory: failing.modes)
        expect((try? Data(contentsOf: failing.modes.appendingPathComponent("Agent.json"))) == agentFile
               && !blocked.rows.contains { $0.mode == "Agent" }
               && !FileManager.default.fileExists(atPath: failing.marker.path),
               "when the Dictionary cannot save, the mode file keeps its words and the move retries")
        failing.remove()

        // A mode file saved by someone else while the Dictionary was saving is left alone.
        let racing = ScopeFixture()
        racing.writeMode("Agent", agentBefore)
        var edited: Data?
        var armed = true
        _ = DictionaryRepository(
            stateURL: racing.state, configURL: racing.config, learnedURL: racing.learned,
            autoURL: racing.auto, deviceID: "mac-a",
            reload: {
                guard armed else { return }
                armed = false
                var changed = agentBefore
                changed["prompt"] = "Edited elsewhere."
                edited = try! JSONSerialization.data(withJSONObject: changed)
                try! edited!.write(to: racing.modes.appendingPathComponent("Agent.json"))
            },
            modesDirectory: racing.modes)
        expect((try? Data(contentsOf: racing.modes.appendingPathComponent("Agent.json"))) == edited
               && !FileManager.default.fileExists(atPath: racing.marker.path),
               "a mode file that changed underneath is left alone, and the move retries later")
        racing.remove()
    }

    // MARK: - Rename and delete

    private static func testModeRenameMovesScope() {
        let fixture = ScopeFixture()
        let repository = fixture.repository()
        _ = try! repository.add(writeAs: "Rex", mode: "Agent")
        _ = try! repository.add(writeAs: "Claude Code", heardAs: "cloud code", mode: "Agent")
        _ = try! repository.add(writeAs: "Slack", mode: "Message")
        _ = try! repository.add(writeAs: "Rex", mode: "Assistant")

        NotificationCenter.default.post(
            name: .veloraModeRenamed, object: nil, userInfo: ["from": "Agent", "to": "Assistant"])
        waitUntil(timeout: 1) { !repository.rows.contains { $0.mode == "Agent" } }
        let moved = repository.rows.filter { $0.mode == "Assistant" }
        expect(Set(moved.map(\.writeAs)) == ["Rex", "Claude Code"] && moved.count == 2,
               "renaming a mode moves its entries, dropping one the new name already has (got \(moved.map(\.writeAs)))")
        expect(repository.rows.contains { $0.mode == "Message" },
               "renaming one mode leaves the others' entries alone")
        let root = fixture.configRoot()
        expect((root["mode_vocabulary"] as? [String: [String]])?["agent"] == nil
               && ((root["mode_vocabulary"] as? [String: [String]])?["assistant"] ?? []).contains("Rex")
               && (root["mode_replacements"] as? [String: [String: String]])?["assistant"] == ["cloud code": "Claude Code"],
               "the engine's tables follow the rename")
        expect((try? repository.renameMode(from: "Assistant", to: "assistant")) == 0,
               "a rename that only changes case moves nothing")
        fixture.remove()
    }

    // MARK: - The pane's scope logic

    private static func testScopeDisplayAndFilter() {
        func row(_ id: String, mode: String?, source: DictionarySource = .added) -> DictionaryRow {
            DictionaryRow(
                id: id, writeAs: id, heardAs: nil, source: source, isSoftCorrection: false,
                modifiedAt: Date(), mode: mode)
        }
        let rows = [row("a", mode: nil), row("b", mode: "Agent"), row("c", mode: "agent"),
                    row("d", mode: "Gone"), row("e", mode: nil, source: .automatic)]
        typealias Logic = DictionarySettingsLogic
        expect(Logic.scoped(rows, to: .everywhere).map(\.id) == ["a", "e"], "Everywhere lists unscoped entries")
        expect(Logic.scoped(rows, to: .mode("agent")).map(\.id) == ["b", "c"],
               "a mode filter matches its lowercased name")
        expect(Logic.scoped(rows, to: .all).count == 5, "All lists everything")
        expect(Logic.filtered(rows, query: "gone").map(\.id) == ["d"], "search finds entries by mode name")
        expect(Logic.FilterMemo().rows(rows, query: "", filter: .mode("agent")).map(\.id) == ["b", "c"],
               "the pane lists added entries only, in the chosen scope")

        let scopes = DictionaryScopes(modes: [
            Mode(name: "Agent", prompt: "", formatting: "full", apps: [], vocabulary: [], replacements: []),
            Mode(name: "Message", prompt: "", formatting: "light", apps: [], vocabulary: [], replacements: []),
        ])
        expect(scopes.items.map(\.key) == ["agent", "message"], "scopes list one item per mode")
        expect(scopes.display(for: rows[1])?.removed == false && scopes.display(for: rows[0]) == nil,
               "a live mode's entries show its name, an unscoped one shows nothing")
        let gone = scopes.display(for: rows[3])
        expect(gone?.removed == true && gone?.name == "Gone",
               "an entry of a deleted mode keeps the mode's name and reads as removed")
        expect(scopes.moveTargets(for: rows[0]).map(\.title) == ["Agent", "Message"]
               && scopes.moveTargets(for: rows[1]).map(\.title) == ["Everywhere", "Message"],
               "an entry can move to every other scope")

        // The scope bar: All, Everywhere, then only modes holding an entry.
        func titles(_ chips: (visible: [DictionaryScopes.Chip], overflow: [DictionaryScopes.Chip])) -> [String] {
            chips.visible.map(\.title)
        }
        expect(titles(scopes.chips(rows: rows, selected: .all)) == ["All", "Everywhere", "Agent"],
               "the bar lists All, Everywhere, then the modes that hold an entry")
        expect(titles(scopes.chips(rows: rows, selected: .mode("message"))) == ["All", "Everywhere", "Agent", "Message"],
               "a mode selected from elsewhere shows as a chip with no entries")
        let many = DictionaryScopes(modes: (1...8).map {
            Mode(name: "M\($0)", prompt: "", formatting: "full", apps: [], vocabulary: [], replacements: [])
        })
        let manyRows = (1...8).map { row("w\($0)", mode: "M\($0)") }
        let capped = many.chips(rows: manyRows, selected: .all)
        expect(capped.visible.count == 6 && capped.overflow.count == 4,
               "more than six chips keep six and move the rest to a More menu")
        let pinned = many.chips(rows: manyRows, selected: .mode("m8"))
        expect(pinned.visible.last?.filter == .mode("m8") && pinned.overflow.count == 4
               && !pinned.overflow.contains { $0.filter == .mode("m8") },
               "a selected mode in the overflow takes the last visible chip")
    }

    // MARK: - Test Dictionary

    private final class FakeEngine {
        var asked: [[String: Any]] = []
        var completions: [String: ([String: Any]?) -> Void] = [:]
        var cancelled: [String?] = []
        var ready = true
        private var next = 0

        func ask(
            _ command: [String: Any], _ timeout: TimeInterval,
            _ completion: @escaping ([String: Any]?) -> Void
        ) -> String? {
            guard ready else {
                completion(nil)
                return nil
            }
            next += 1
            asked.append(command)
            completions["q\(next)"] = completion
            return "q\(next)"
        }

        func reply(_ id: String, _ payload: [String: Any]?) {
            completions.removeValue(forKey: id)?(payload)
        }
    }

    private static func testDictionaryTester() {
        let engine = FakeEngine()
        let tester = DictionaryTester(
            debounce: 0.05, ask: engine.ask, cancel: { engine.cancelled.append($0) })
        expect(tester.state == .idle, "the tester starts empty")

        tester.text = "open"
        tester.text = "open cloud"
        tester.text = "open cloud code in valora"
        waitUntil(timeout: 1) { !engine.asked.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        expect(engine.asked.count == 1
               && engine.asked[0]["cmd"] as? String == "test_dictionary"
               && engine.asked[0]["text"] as? String == "open cloud code in valora"
               && engine.asked[0]["mode"] == nil,
               "typing is debounced into one test_dictionary question with the latest text (\(engine.asked.count))")

        let reply: [String: Any] = [
            "event": "dictionary_tested", "before": "open cloud code in valora",
            "after": "open Claude Code in Velora", "mode": "Agent",
            "rules": [
                ["heard": "cloud code", "written": "Claude Code", "scope": "agent"],
                ["heard": "valora", "written": "Velora", "scope": "global"],
            ],
            "vocabulary": ["Rex"],
        ]
        engine.reply("q1", reply)
        guard case .report(let report) = tester.state else {
            expect(false, "an answer becomes a report (state \(tester.state))")
            return
        }
        expect(report.after == "open Claude Code in Velora" && report.rules.count == 2
               && report.rules[0] == .init(heard: "cloud code", written: "Claude Code", scope: "agent")
               && report.rules[1].scope == "global",
               "the report carries the rules that fired with their scope")
        let highlighted = DictionarySettingsLogic.highlighted(report)
        let marked = highlighted.runs.filter { $0.backgroundColor != nil }.map { String(highlighted[$0.range].characters) }
        expect(marked.joined().contains("Claude") && marked.joined().contains("Velora")
               && !marked.joined().contains("open"),
               "the changed words are highlighted and the rest is not (\(marked))")

        // A newer question makes an older answer irrelevant.
        tester.mode = "Agent"
        waitUntil(timeout: 1) { engine.asked.count == 2 }
        expect(engine.asked.last?["mode"] as? String == "Agent", "choosing a mode asks again in that mode")
        tester.text = "valora again"
        waitUntil(timeout: 1) { engine.asked.count == 3 }
        expect(engine.cancelled.contains { $0 == "q2" }, "the question still waiting is cancelled")
        engine.reply("q2", ["before": "stale", "after": "stale", "rules": []])
        expect(tester.state == .report(report), "a stale answer does not replace the result")
        engine.reply("q3", ["before": "valora again", "after": "Velora again", "rules": []])
        if case .report(let latest) = tester.state {
            expect(latest.after == "Velora again" && latest.rules.isEmpty, "the newest answer wins")
        } else {
            expect(false, "the newest answer becomes the report")
        }

        tester.text = "   "
        expect(tester.state == .idle, "clearing the text clears the result")

        // Not ready, or silent, or refused: one quiet state, never an error.
        engine.ready = false
        tester.send()
        expect(tester.state == .unavailable, "an engine that is not ready is a quiet unavailable state")
        engine.ready = true
        tester.text = "hello"
        tester.send()
        engine.reply("q4", nil)
        expect(tester.state == .unavailable, "an unanswered question is unavailable too")
        tester.send()
        engine.reply("q5", ["event": "dictionary_tested", "error": "Enter some text to test."])
        expect(tester.state == .refused("Enter some text to test."), "the engine's refusal is shown as is")
        expect(DictionaryTester.state(from: ["unexpected": 1]) == .unavailable,
               "a reply without a report is unavailable")
    }
}
#endif
