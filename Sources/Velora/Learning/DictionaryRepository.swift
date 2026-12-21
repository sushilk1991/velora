import Combine
import Foundation

extension Notification.Name {
    static let veloraDictionaryDidChange = Notification.Name("VeloraDictionaryDidChange")
}

enum DictionarySource: String, Codable, CaseIterable {
    case added = "Added"
    case learned = "Learned"
    case automatic = "Auto"
}

struct DictionaryRow: Identifiable, Equatable {
    let id: String
    let writeAs: String
    let heardAs: String?
    let source: DictionarySource
    let isSoftCorrection: Bool
    let modifiedAt: Date
    /// The mode this word or rule is limited to; nil applies everywhere.
    var mode: String?
}

/// A word or rule to place in a mode's scope.
struct ScopedDictionaryDraft: Equatable {
    let mode: String
    let writeAs: String
    let heardAs: String?
}

enum DictionaryRepositoryError: Error, LocalizedError {
    case missingEntry
    case notManual
    case duplicateEntry(String)
    case conflictingRule(heardAs: String, existingWriteAs: String)
    case couldNotPersist
    case couldNotProject

    var errorDescription: String? {
        switch self {
        case .missingEntry: return "That dictionary entry no longer exists."
        case .notManual: return "Learned entries must be forgotten rather than edited."
        case .duplicateEntry(let writeAs):
            return "“\(writeAs)” is already in your Dictionary."
        case .conflictingRule(let heardAs, let existingWriteAs):
            return "When Velora hears “\(heardAs)”, it already writes “\(existingWriteAs)”. Edit that entry instead."
        case .couldNotPersist: return "Velora could not save the dictionary on this Mac."
        case .couldNotProject: return "Velora saved the dictionary but could not update the speech engine."
        }
    }
}

struct DictionaryImportResult: Equatable {
    let added: Int
    let keptExisting: Int
}

/// Canonical local owner for all portable dictionary state. Engine files are
/// projections: the cloud coordinator and Settings mutate this repository,
/// then the repository persists first, projects second, and requests a reload.
final class DictionaryRepository: ObservableObject {
    @Published private(set) var rows: [DictionaryRow] = []
    @Published private(set) var lastError: String?

    private(set) var document: DictionaryDocument
    private let stateURL: URL
    private let configURL: URL
    private let learning: LearningStore
    private let autoVocab: AutoVocabStore
    private let deviceID: String
    private let now: () -> Date
    private let reload: () -> Void
    private var projectionIsCurrent = false
    private var renameObserver: NSObjectProtocol?

    static var defaultStateURL: URL {
        AppConfig.veloraDirectory.appendingPathComponent("dictionary_sync.json")
    }

    init(
        stateURL: URL = DictionaryRepository.defaultStateURL,
        configURL: URL = AppConfig.configFileURL,
        learnedURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".velora/learned.json"),
        autoURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".velora/auto_learned.json"),
        deviceID: String = DictionaryRepository.persistedDeviceID(),
        now: @escaping () -> Date = Date.init,
        reload: @escaping () -> Void = {},
        modesDirectory: URL? = nil
    ) {
        self.stateURL = stateURL
        self.configURL = configURL
        learning = LearningStore(url: learnedURL)
        autoVocab = AutoVocabStore(url: autoURL)
        self.deviceID = deviceID
        self.now = now
        self.reload = reload

        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? DictionaryDocument.decode(data) {
            document = decoded
        } else {
            document = Self.migrate(
                configURL: configURL,
                learning: learning,
                autoVocab: autoVocab,
                deviceID: deviceID,
                at: now())
        }
        if !persist(document) {
            lastError = DictionaryRepositoryError.couldNotPersist.localizedDescription
        }
        projectionIsCurrent = project(document)
        if !projectionIsCurrent {
            lastError = DictionaryRepositoryError.couldNotProject.localizedDescription
        }
        refreshRows()

        // A mode renamed in Modes takes its words and rules with it.
        renameObserver = NotificationCenter.default.addObserver(
            forName: .veloraModeRenamed, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let from = note.userInfo?["from"] as? String,
                  let to = note.userInfo?["to"] as? String else { return }
            do { try self.renameMode(from: from, to: to) } catch {
                NSLog("Velora: could not move dictionary entries to renamed mode: \(error)")
            }
        }
        // Words and rules that lived in mode files move into the Dictionary
        // once, as entries scoped to their mode.
        DictionaryModeMigration.run(
            repository: self,
            modesDirectory: modesDirectory
                ?? stateURL.deletingLastPathComponent().appendingPathComponent("modes", isDirectory: true),
            markerURL: stateURL.deletingLastPathComponent()
                .appendingPathComponent("dictionary_modes_migrated"))
    }

    deinit {
        if let renameObserver { NotificationCenter.default.removeObserver(renameObserver) }
    }

    @discardableResult
    func add(writeAs: String, heardAs: String? = nil, mode: String? = nil) throws -> DictionaryRow {
        let date = now()
        let desired = try DictionaryEntry.manual(
            writeAs: writeAs,
            heardAs: normalizedOptional(heardAs),
            mode: mode,
            deviceID: deviceID,
            at: date,
            generation: document.generation(for: .manual))
        let entry: DictionaryEntry
        if let existing = document.entry(id: desired.logicalKey) {
            if isActive(existing) { throw collisionError(existing: existing, desired: desired) }
            entry = try existing.readding(
                writeAs: desired.writeAs, deviceID: deviceID, at: date)
                .withGeneration(document.generation(for: .manual))
        } else {
            entry = desired
        }
        try commit(document.upserting(entry))
        return row(for: entry)
    }

    func update(id: String, writeAs: String, heardAs: String? = nil) throws {
        try update(id: id, writeAs: writeAs, heardAs: heardAs, mode: document.entry(id: id)?.mode)
    }

    /// Edits an added word or rule, and moves it to `mode` (nil: everywhere).
    /// The scope is part of an entry's identity, so a move to a scope that
    /// already holds the same phrase is refused, as any other collision is.
    func update(id: String, writeAs: String, heardAs: String?, mode: String?) throws {
        guard let existing = document.entry(id: id), !existing.deleted else {
            throw DictionaryRepositoryError.missingEntry
        }
        guard existing.namespace == .manual else { throw DictionaryRepositoryError.notManual }
        let date = now()
        let desired = try DictionaryEntry.manual(
            writeAs: writeAs,
            heardAs: normalizedOptional(heardAs),
            mode: mode,
            deviceID: deviceID,
            at: date,
            generation: document.generation(for: .manual))
        var next = document
        if desired.logicalKey == existing.logicalKey {
            next = next.upserting(try existing.revising(
                writeAs: desired.writeAs, deviceID: deviceID, at: date))
        } else {
            next = next.upserting(existing.deleting(deviceID: deviceID, at: date))
            if let collision = next.entry(id: desired.logicalKey) {
                if isActive(collision) {
                    throw collisionError(existing: collision, desired: desired)
                }
                let replacement = try collision.readding(
                    writeAs: desired.writeAs, deviceID: deviceID, at: date)
                    .withGeneration(next.generation(for: .manual))
                next = next.upserting(replacement)
            } else {
                next = next.upserting(desired)
            }
        }
        try commit(next)
    }

    /// Moves every active entry scoped to `old` to `new`, in one commit. An
    /// entry the new mode already has is dropped from the old scope instead.
    /// Returns how many moved.
    @discardableResult
    func renameMode(from old: String, to new: String) throws -> Int {
        let oldKey = DictionaryScope.key(old)
        let target = try DictionaryScope.validated(new)
        guard oldKey != DictionaryScope.key(target) else { return 0 }
        let moving = document.activeEntries.filter { $0.scopeKey == oldKey }
        guard !moving.isEmpty else { return 0 }
        let date = now()
        var next = document
        for entry in moving {
            next = next.upserting(entry.deleting(deviceID: deviceID, at: date))
            let desired = try DictionaryEntry.manual(
                writeAs: entry.writeAs, heardAs: entry.heardAs, mode: target,
                deviceID: deviceID, at: date, generation: next.generation(for: .manual))
            if let present = next.entry(id: desired.logicalKey), next.isActive(present) { continue }
            next = try placing(desired, into: next, at: date)
        }
        try commit(next)
        return moving.count
    }

    /// Makes sure each draft is an active scoped entry, in one commit. Returns
    /// the indices now present exactly as given: added, revived, or already
    /// there. A draft that is invalid, or clashes with a different active
    /// entry for the same word or phrase, is left out and nothing is
    /// overwritten. Throws when the dictionary could not be saved or
    /// projected, so the caller keeps its source data.
    func ensureScoped(_ drafts: [ScopedDictionaryDraft]) throws -> Set<Int> {
        var next = document
        let date = now()
        var satisfied: Set<Int> = []
        for (index, draft) in drafts.enumerated() {
            guard let desired = try? DictionaryEntry.manual(
                writeAs: draft.writeAs, heardAs: draft.heardAs, mode: draft.mode,
                deviceID: deviceID, at: date, generation: next.generation(for: .manual))
            else { continue }
            if let existing = next.entry(id: desired.logicalKey), next.isActive(existing) {
                if existing.writeAs == desired.writeAs { satisfied.insert(index) }
                continue
            }
            guard let placed = try? placing(desired, into: next, at: date) else { continue }
            next = placed
            satisfied.insert(index)
        }
        if next != document { try commit(next) } else { try ensureProjectionCurrent() }
        return satisfied
    }

    /// `desired`, as a new entry or a revival of its tombstone; an active
    /// entry at its key is a collision.
    private func placing(
        _ desired: DictionaryEntry, into base: DictionaryDocument, at date: Date
    ) throws -> DictionaryDocument {
        guard let collision = base.entry(id: desired.logicalKey) else { return base.upserting(desired) }
        if base.isActive(collision) { throw collisionError(existing: collision, desired: desired) }
        return base.upserting(try collision.readding(
            writeAs: desired.writeAs, deviceID: deviceID, at: date)
            .withGeneration(base.generation(for: .manual)))
    }

    /// Converts a learned correction into an explicit user-owned rule in one
    /// transaction, so failure cannot leave both or neither entry active.
    func promoteLearned(
        id: String,
        writeAs: String,
        heardAs: String
    ) throws {
        guard let existing = document.entry(id: id), isActive(existing) else {
            throw DictionaryRepositoryError.missingEntry
        }
        guard existing.namespace == .learned else { throw DictionaryRepositoryError.notManual }
        let date = now()
        let desired = try DictionaryEntry.manual(
            writeAs: writeAs,
            heardAs: heardAs,
            deviceID: deviceID,
            at: date,
            generation: document.generation(for: .manual))
        var next = document
        if let collision = document.entry(id: desired.logicalKey) {
            if isActive(collision) {
                throw collisionError(existing: collision, desired: desired)
            }
            next = next.upserting(try collision.readding(
                writeAs: desired.writeAs, deviceID: deviceID, at: date)
                .withGeneration(next.generation(for: .manual)))
        } else {
            next = next.upserting(desired)
        }
        next = next.upserting(existing.deleting(deviceID: deviceID, at: date))
        try commit(next)
    }

    /// Undo only the exact version created by this UI action. Sync, a clear,
    /// or an intervening edit must never be undone by an older sheet.
    func undoAddition(_ expected: DictionaryEntry) throws -> Bool {
        guard document.entry(id: expected.logicalKey) == expected, isActive(expected) else { return false }
        try remove(id: expected.logicalKey)
        return true
    }

    func remove(id: String) throws {
        guard let existing = document.entry(id: id), isActive(existing) else {
            throw DictionaryRepositoryError.missingEntry
        }
        var next = document.upserting(existing.deleting(deviceID: deviceID, at: now()))
        // A removed auto term becomes an explicit ban so the device-local miner
        // cannot immediately nominate it again.
        if existing.kind == .autoTerm,
           let ban = try? DictionaryEntry.automatic(
               term: existing.writeAs,
               banned: true,
               deviceID: deviceID,
               at: now(),
               generation: next.generation(for: .auto)) {
            next = next.upserting(ban)
        }
        try commit(next)
    }

    func clear(_ namespace: DictionaryNamespace) throws {
        var next = document
        let activeAutoTerms = namespace == .auto
            ? document.activeEntries.filter { $0.kind == .autoTerm }
            : []
        next = next.clearing(namespace, deviceID: deviceID, at: now())
        if namespace == .auto {
            for term in activeAutoTerms {
                if let ban = try? DictionaryEntry.automatic(
                    term: term.writeAs,
                    banned: true,
                    deviceID: deviceID,
                    at: now(),
                    generation: next.generation(for: .auto)) {
                    next = next.upserting(ban)
                }
            }
        }
        try commit(next)
    }

    /// Pull edit-learning into canonical state after DictationController
    /// observes an edit.
    @discardableResult
    func observeCorrections(
        _ corrections: [(wrong: String, right: String)]
    ) -> [(wrong: String, right: String)] {
        let committed = learning.observe(corrections)
        let hasPending = learning.hasPending(corrections)
        // Always reconcile the durable learned projection. If a previous
        // canonical write/project failed, observing the pair again must repair
        // the feed-forward path even though LearningStore no longer calls it a
        // new commit. Only a genuinely new commit is returned for HUD feedback.
        guard captureLearning() else {
            // learned.json is a projection, not a second source of truth. Do
            // not leave a newly confirmed pair ahead of canonical state: the
            // next launch would otherwise project stale canonical data over it.
            for correction in committed {
                _ = learning.remove(wrong: correction.wrong)
            }
            return []
        }
        if hasPending && committed.isEmpty {
            // No canonical row changes on the first sighting, but Config must
            // reload counts now so the pending wrong side is removed from any
            // already-live auto vocabulary.
            reload()
        }
        return committed
    }

    @discardableResult
    func captureLearning() -> Bool {
        let snapshot = learning.portableSnapshot()
        var next = document
        let date = now()
        var capturedKeys: Set<String> = []
        for (wrong, right) in snapshot.replacements {
            if let entry = try? DictionaryEntry.learned(
                wrong: wrong, right: right, soft: false,
                deviceID: deviceID, at: date,
                generation: next.generation(for: .learned)) {
                capturedKeys.insert(entry.logicalKey)
                next = upsertingCaptured(entry, into: next, at: date)
            }
        }
        for (wrong, right) in snapshot.softReplacements {
            if let entry = try? DictionaryEntry.learned(
                wrong: wrong, right: right, soft: true,
                deviceID: deviceID, at: date,
                generation: next.generation(for: .learned)) {
                capturedKeys.insert(entry.logicalKey)
                next = upsertingCaptured(entry, into: next, at: date)
            }
        }
        // LearningStore is bounded. If it evicts a confirmed correction, carry
        // that removal into canonical state instead of leaving an old rule active
        // forever after it disappeared from learned.json.
        let staleLearned = next.activeEntries.filter {
            $0.namespace == .learned && !capturedKeys.contains($0.logicalKey)
        }
        for entry in staleLearned {
            next = next.upserting(entry.deleting(deviceID: deviceID, at: date))
        }
        for term in snapshot.standaloneVocabulary {
            if let entry = try? DictionaryEntry.manual(
                writeAs: term, deviceID: deviceID, at: date,
                generation: next.generation(for: .manual)) {
                next = upsertingCaptured(entry, into: next, at: date)
            }
        }
        if next == document {
            do {
                try ensureProjectionCurrent()
                return true
            } catch {
                lastError = error.localizedDescription
                return false
            }
        }
        do {
            // Automatic learning only earns a HUD confirmation when canonical
            // state and its engine projections agree. Manual Settings changes
            // deliberately remain durable on projection failure; background
            // learning instead rolls its canonical mutation back.
            try commit(next, rollbackOnProjectionFailure: true)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Pull confirmed miner terms/bans into canonical state without copying its
    /// candidates or history checkpoint.
    func captureAutoVocabulary() {
        let snapshot = autoVocab.portableSnapshot()
        var next = document
        let date = now()
        for term in snapshot.terms {
            if let entry = try? DictionaryEntry.automatic(
                term: term, banned: false, deviceID: deviceID, at: date,
                generation: next.generation(for: .auto)) {
                next = upsertingCaptured(entry, into: next, at: date)
            }
        }
        for term in snapshot.banned {
            if let entry = try? DictionaryEntry.automatic(
                term: term, banned: true, deviceID: deviceID, at: date,
                generation: next.generation(for: .auto)) {
                next = upsertingCaptured(entry, into: next, at: date)
            }
        }
        guard next != document else { return }
        do { try commit(next) } catch { lastError = error.localizedDescription }
    }

    /// Explicit account-boundary action: unlike normal remote sync/import,
    /// this replaces local portable state instead of merging it.
    func replace(with replacement: DictionaryDocument) throws {
        try commit(replacement, preservingDeviceLearning: false)
    }

    /// A user export is a portable snapshot, not synchronization history.
    /// Tombstones and clear generations stay in the private sync document so a
    /// deleted name cannot leak into a file the user intentionally shares.
    func exportData() throws -> Data {
        try DictionaryDocument(entries: document.activeEntries).encoded()
    }

    /// iCloud reconciliation needs tombstones and clear generations to prevent
    /// deleted entries from returning on another Mac.
    func syncData() throws -> Data { try document.encoded() }

    /// An Apple Account decision moves only confirmed canonical entries. Local
    /// pending corrections and miner candidates must not cross the boundary.
    func resetDeviceLearningState() throws {
        projectionIsCurrent = false
        guard project(document, preservingDeviceLearning: false) else {
            lastError = DictionaryRepositoryError.couldNotProject.localizedDescription
            throw DictionaryRepositoryError.couldNotProject
        }
        projectionIsCurrent = true
        lastError = nil
        reload()
    }

    /// Explicit file import is additive. Unlike cloud reconciliation, imported
    /// clear generations and tombstones never delete local entries; the user is
    /// choosing terms to add, not replacing this Mac's synchronization history.
    @discardableResult
    func importData(_ data: Data) throws -> DictionaryImportResult {
        let incoming = try decodeImport(data)
        var next = document
        var added = 0
        var keptExisting = 0
        let date = now()
        for entry in incoming.activeEntries {
            if next.activeEntries.contains(where: { $0.logicalKey == entry.logicalKey }) {
                keptExisting += 1
                continue
            }
            let imported: DictionaryEntry
            if let inactive = next.entry(id: entry.logicalKey) {
                imported = try inactive.readding(
                    writeAs: entry.writeAs, deviceID: deviceID, at: date)
                    .withGeneration(next.generation(for: entry.namespace))
            } else {
                imported = entry.withGeneration(next.generation(for: entry.namespace))
            }
            next = next.upserting(imported)
            added += 1
        }
        if next != document { try commit(next) }
        return DictionaryImportResult(added: added, keptExisting: keptExisting)
    }

    /// Throwing form used by iCloud sync so transport/decode failures are not
    /// conflated with a valid document that could not be persisted or
    /// projected into the live speech engine.
    func mergeRemote(_ incoming: DictionaryDocument) throws {
        let merged = document.merged(with: incoming)
        if merged != document {
            try commit(merged)
        } else {
            try ensureProjectionCurrent()
        }
    }

    func ensureProjectionCurrent() throws {
        guard !projectionIsCurrent else { return }
        guard project(document) else {
            lastError = DictionaryRepositoryError.couldNotProject.localizedDescription
            throw DictionaryRepositoryError.couldNotProject
        }
        projectionIsCurrent = true
        lastError = nil
        reload()
    }

    private func isActive(_ entry: DictionaryEntry) -> Bool {
        document.isActive(entry)
    }

    private func collisionError(
        existing: DictionaryEntry,
        desired: DictionaryEntry
    ) -> DictionaryRepositoryError {
        if existing.writeAs.caseInsensitiveCompare(desired.writeAs) == .orderedSame {
            return .duplicateEntry(existing.writeAs)
        }
        return .conflictingRule(
            heardAs: desired.heardAs ?? desired.writeAs,
            existingWriteAs: existing.writeAs)
    }

    private func commit(
        _ next: DictionaryDocument,
        preservingDeviceLearning: Bool = true,
        rollbackOnProjectionFailure: Bool = false
    ) throws {
        let previous = document
        guard persist(next) else { throw DictionaryRepositoryError.couldNotPersist }
        document = next
        refreshRows()
        projectionIsCurrent = false
        guard project(next, preservingDeviceLearning: preservingDeviceLearning) else {
            if rollbackOnProjectionFailure, persist(previous) {
                document = previous
                refreshRows()
                projectionIsCurrent = project(
                    previous, preservingDeviceLearning: preservingDeviceLearning)
                if projectionIsCurrent {
                    reload()
                }
            }
            lastError = DictionaryRepositoryError.couldNotProject.localizedDescription
            NotificationCenter.default.post(name: .veloraDictionaryDidChange, object: self)
            throw DictionaryRepositoryError.couldNotProject
        }
        projectionIsCurrent = true
        lastError = nil
        reload()
        NotificationCenter.default.post(name: .veloraDictionaryDidChange, object: self)
    }

    private func persist(_ document: DictionaryDocument) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try document.encoded().write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
            return true
        } catch {
            NSLog("Velora: failed to persist personal dictionary: \(error)")
            return false
        }
    }

    private func project(
        _ document: DictionaryDocument,
        preservingDeviceLearning: Bool = true
    ) -> Bool {
        let active = document.activeEntries
        let manual = active.filter { $0.namespace == .manual }
        var snapshot = AppConfig.ManualDictionarySnapshot(
            vocabulary: Self.deduplicated(manual.filter { $0.mode == nil }.map(\.writeAs)),
            replacements: [:])
        for entry in manual {
            guard let heard = entry.heardAs, entry.kind == .manualReplacement else { continue }
            if let scope = entry.scopeKey {
                snapshot.modeReplacements[scope, default: [:]][Self.normalized(heard)] = entry.writeAs
            } else {
                snapshot.replacements[Self.normalized(heard)] = entry.writeAs
            }
        }
        for entry in manual {
            if let scope = entry.scopeKey { snapshot.modeVocabulary[scope, default: []].append(entry.writeAs) }
        }
        guard AppConfig.applyManualDictionary(snapshot, at: configURL) else { return false }

        var hard: [String: String] = [:]
        var soft: [String: String] = [:]
        for entry in active where entry.namespace == .learned {
            guard let heard = entry.heardAs else { continue }
            if entry.kind == .learnedSoft {
                soft[Self.normalized(heard)] = entry.writeAs
            } else {
                hard[Self.normalized(heard)] = entry.writeAs
            }
        }
        guard learning.applyPortableSnapshot(
            .init(
                replacements: hard,
                softReplacements: soft,
                standaloneVocabulary: []),
            preservingPendingCounts: preservingDeviceLearning)
        else { return false }

        let autoTerms = active.filter { $0.kind == .autoTerm }.map(\.writeAs)
        let autoBans = active.filter { $0.kind == .autoBan }.map(\.writeAs)
        guard autoVocab.applyPortableSnapshot(
            .init(terms: autoTerms, banned: autoBans),
            preservingDeviceState: preservingDeviceLearning)
        else { return false }
        return true
    }

    private func refreshRows() {
        let banned = Set(document.activeEntries.filter { $0.kind == .autoBan }.map {
            Self.normalized($0.writeAs)
        })
        rows = document.activeEntries.compactMap { entry in
            if entry.kind == .autoBan { return nil }
            if entry.kind == .autoTerm && banned.contains(Self.normalized(entry.writeAs)) {
                return nil
            }
            return row(for: entry)
        }.sorted {
            // Newest first, so a term Velora just learned surfaces at the top
            // instead of vanishing into an alphabetical middle (users read the
            // unchanged list head as "learning stopped"). Search covers lookup.
            if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt > $1.modifiedAt }
            let comparison = $0.writeAs.localizedCaseInsensitiveCompare($1.writeAs)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    private func row(for entry: DictionaryEntry) -> DictionaryRow {
        let source: DictionarySource
        switch entry.namespace {
        case .manual: source = .added
        case .learned: source = .learned
        case .auto: source = .automatic
        }
        return DictionaryRow(
            id: entry.logicalKey,
            writeAs: entry.writeAs,
            heardAs: entry.heardAs,
            source: source,
            isSoftCorrection: entry.kind == .learnedSoft,
            modifiedAt: entry.modifiedAt,
            mode: entry.mode)
    }

    private func upsertingCaptured(
        _ captured: DictionaryEntry,
        into document: DictionaryDocument,
        at date: Date
    ) -> DictionaryDocument {
        guard let existing = document.entry(id: captured.logicalKey) else {
            return document.upserting(captured)
        }
        if isActive(existing) && existing.writeAs == captured.writeAs { return document }
        let next = existing.deleted
            ? try? existing.readding(writeAs: captured.writeAs, deviceID: deviceID, at: date)
            : try? existing.revising(writeAs: captured.writeAs, deviceID: deviceID, at: date)
        return next.map { document.upserting($0.withGeneration(captured.generation)) } ?? document
    }

    private func decodeImport(_ data: Data) throws -> DictionaryDocument {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           root["schema_version"] == nil {
            let legacy = try JSONDecoder().decode(LearningStore.PortableSnapshot.self, from: data)
            let date = now()
            var entries = legacy.replacements.compactMap { wrong, right in
                try? DictionaryEntry.learned(
                    wrong: wrong, right: right, soft: false,
                    deviceID: deviceID, at: date)
            }
            entries += legacy.softReplacements.compactMap { wrong, right in
                try? DictionaryEntry.learned(
                    wrong: wrong, right: right, soft: true,
                    deviceID: deviceID, at: date)
            }
            entries += legacy.standaloneVocabulary.compactMap { term in
                try? DictionaryEntry.manual(writeAs: term, deviceID: deviceID, at: date)
            }
            return DictionaryDocument(entries: entries)
        }
        return try DictionaryDocument.decode(data)
    }

    private static func migrate(
        configURL: URL,
        learning: LearningStore,
        autoVocab: AutoVocabStore,
        deviceID: String,
        at date: Date
    ) -> DictionaryDocument {
        var entries: [DictionaryEntry] = []
        let manual = AppConfig.manualDictionarySnapshot(at: configURL)
        entries += manual.vocabulary.compactMap {
            try? DictionaryEntry.manual(writeAs: $0, deviceID: deviceID, at: date)
        }
        entries += manual.replacements.compactMap { heard, written in
            try? DictionaryEntry.manual(
                writeAs: written, heardAs: heard, deviceID: deviceID, at: date)
        }
        for (mode, terms) in manual.modeVocabulary {
            entries += terms.compactMap {
                try? DictionaryEntry.manual(writeAs: $0, mode: mode, deviceID: deviceID, at: date)
            }
        }
        for (mode, rules) in manual.modeReplacements {
            entries += rules.compactMap { heard, written in
                try? DictionaryEntry.manual(
                    writeAs: written, heardAs: heard, mode: mode, deviceID: deviceID, at: date)
            }
        }
        let learned = learning.portableSnapshot()
        entries += learned.replacements.compactMap { wrong, right in
            try? DictionaryEntry.learned(
                wrong: wrong, right: right, soft: false, deviceID: deviceID, at: date)
        }
        entries += learned.softReplacements.compactMap { wrong, right in
            try? DictionaryEntry.learned(
                wrong: wrong, right: right, soft: true, deviceID: deviceID, at: date)
        }
        entries += learned.standaloneVocabulary.compactMap {
            try? DictionaryEntry.manual(writeAs: $0, deviceID: deviceID, at: date)
        }
        let auto = autoVocab.portableSnapshot()
        entries += auto.terms.compactMap {
            try? DictionaryEntry.automatic(
                term: $0, banned: false, deviceID: deviceID, at: date)
        }
        entries += auto.banned.compactMap {
            try? DictionaryEntry.automatic(
                term: $0, banned: true, deviceID: deviceID, at: date)
        }
        return DictionaryDocument(entries: entries)
    }

    private func normalizedOptional(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func deduplicated(_ terms: [String]) -> [String] {
        var seen: Set<String> = []
        return terms.filter { seen.insert(normalized($0)).inserted }
    }

    private static func persistedDeviceID() -> String {
        let key = "velora.dictionary.deviceID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let identifier = UUID().uuidString.lowercased()
        UserDefaults.standard.set(identifier, forKey: key)
        return identifier
    }
}
