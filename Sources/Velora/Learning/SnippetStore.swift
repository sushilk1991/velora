import Combine
import Foundation
import SwiftUI

struct VoiceSnippet: Codable, Identifiable, Equatable {
    let id: UUID
    var trigger: String
    var text: String

    static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }
}

enum SnippetError: LocalizedError {
    case invalid, duplicate, full, unreadable
    var errorDescription: String? {
        switch self {
        case .invalid: return "Use a trigger of 1–60 characters and text of 1–4,000 characters. Triggers cannot be voice commands."
        case .duplicate: return "A snippet already uses this trigger."
        case .full: return "You can save up to 200 snippets."
        case .unreadable: return "The saved snippets could not be read. The file has been left unchanged."
        }
    }
}

final class SnippetStore: ObservableObject {
    private struct Document: Codable { let version: Int; let snippets: [VoiceSnippet] }
    @Published private(set) var snippets: [VoiceSnippet] = []
    @Published private(set) var error: String?
    private let url: URL
    private var canWrite = true

    init(url: URL = AppConfig.veloraDirectory.appendingPathComponent("snippets.json")) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 4_000_000 else { throw SnippetError.unreadable }
            let document = try JSONDecoder().decode(Document.self, from: data)
            guard document.version == 1, document.snippets.count <= 200,
                  Set(document.snippets.map(\.id)).count == document.snippets.count,
                  Set(document.snippets.map { VoiceSnippet.key($0.trigger) }).count == document.snippets.count,
                  document.snippets.allSatisfy(Self.valid) else { throw SnippetError.unreadable }
            snippets = document.snippets
        } catch { canWrite = false; self.error = SnippetError.unreadable.localizedDescription }
    }

    static func valid(_ snippet: VoiceSnippet) -> Bool {
        let key = VoiceSnippet.key(snippet.trigger)
        return !key.isEmpty && snippet.trigger.unicodeScalars.count <= 60
            && !snippet.trigger.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !snippet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && snippet.text.unicodeScalars.count <= 4_000
            && !snippet.text.unicodeScalars.contains(where: { $0.value == 0 })
            && VoiceCommand.parse(text: key, raw: key) == nil
    }

    func save(trigger: String, text: String, replacing id: UUID? = nil) throws {
        guard canWrite else { throw SnippetError.unreadable }
        let item = VoiceSnippet(id: id ?? UUID(), trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines), text: text)
        guard Self.valid(item) else { throw SnippetError.invalid }
        guard !snippets.contains(where: { $0.id != item.id && VoiceSnippet.key($0.trigger) == VoiceSnippet.key(item.trigger) })
        else { throw SnippetError.duplicate }
        var candidate = snippets.filter { $0.id != item.id }
        guard candidate.count < 200 else { throw SnippetError.full }
        candidate.append(item)
        try persist(candidate)
    }

    func delete(_ id: UUID) throws {
        guard canWrite else { throw SnippetError.unreadable }
        try persist(snippets.filter { $0.id != id })
    }

    private func persist(_ candidate: [VoiceSnippet]) throws {
        let data = try JSONEncoder().encode(Document(version: 1, snippets: candidate))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        snippets = candidate
        error = nil
    }
}

/// The Snippets list. Click a snippet to edit it in place; it saves when you
/// press Done, open another snippet, or leave. Header Add starts a new one.
///
///     ┌───────────────────────────────────────────────┐
///     │ my signature                                  │
///     │ Sushil Kumar, Velora                          │
///     │   ├───────────────────────────────────────┤   │
///     │ [trigger field]                               │
///     │ [text editor]                 Delete   Done   │
///     └───────────────────────────────────────────────┘
struct SnippetSettingsCard: View {
    /// Counts the header's Add presses; each starts a new snippet.
    let newRequests: Int
    @StateObject private var store: SnippetStore
    @State private var editingID: UUID?
    @State private var trigger = ""
    @State private var text = ""
    @State private var message: String?
    @FocusState private var triggerFocused: Bool

    /// Stands for the snippet being added, until it has an identity of its own.
    private static let newSnippetID = UUID()

    init(newRequests: Int = 0, store: SnippetStore = SnippetStore()) {
        self.newRequests = newRequests
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        GroupCard {
            if store.snippets.isEmpty && editingID != Self.newSnippetID {
                ContentUnavailableView {
                    Label("No snippets yet", systemImage: "text.badge.plus")
                } description: {
                    Text("Use Add. Say a trigger on its own to insert the saved text.")
                }
                .padding(.vertical, VeloraSpacing.xl)
            }
            if editingID == Self.newSnippetID {
                editor(for: nil)
            }
            ForEach(Array(store.snippets.enumerated()), id: \.element.id) { index, item in
                if index > 0 || editingID == Self.newSnippetID { GroupDivider() }
                if editingID == item.id {
                    editor(for: item)
                } else {
                    Button { startEditing(item) } label: {
                        DictionaryRowLayout(
                            title: item.trigger,
                            caption: item.text.split(separator: "\n").first.map(String.init)
                        ) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(VeloraPanel.ink3)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.trigger)
                    .accessibilityHint("Edit snippet")
                }
            }
        }
        .onChange(of: newRequests) { _, _ in
            guard commit() else { return }
            editingID = Self.newSnippetID
            trigger = ""
            text = ""
            message = nil
            triggerFocused = true
        }
        .onDisappear { _ = commit() }
    }

    private func editor(for item: VoiceSnippet?) -> some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            TextField("Spoken trigger", text: $trigger)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, VeloraSpacing.s)
                .frame(height: DictionaryMetrics.testerFieldHeight)
                .veloraWell(radius: DictionaryMetrics.wellRadius)
                .focused($triggerFocused)
            TextEditor(text: $text)
                .font(.system(size: 13))
                .frame(minHeight: 96)
                .scrollContentBackground(.hidden)
                .padding(VeloraSpacing.xs)
                .veloraWell(radius: DictionaryMetrics.wellRadius)
                .accessibilityLabel("Snippet text")
            if let error = message ?? store.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .symbolRenderingMode(.multicolor)
            }
            HStack {
                Spacer()
                if let item {
                    Button("Delete", role: .destructive) {
                        do {
                            try store.delete(item.id)
                            editingID = nil
                            message = nil
                        } catch { message = error.localizedDescription }
                    }
                    .buttonStyle(.capsule)
                }
                Button("Done") { if commit() { editingID = nil } }
                    .buttonStyle(.primaryCapsule)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.m)
    }

    private func startEditing(_ item: VoiceSnippet) {
        guard commit() else { return }
        editingID = item.id
        trigger = item.trigger
        text = item.text
        message = nil
    }

    /// Saves the snippet being edited. True when nothing is left unsaved:
    /// it saved, was unchanged, or was a new one left empty.
    @discardableResult
    private func commit() -> Bool {
        guard let id = editingID else { return true }
        let isNew = id == Self.newSnippetID
        if isNew, trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editingID = nil
            return true
        }
        if let existing = store.snippets.first(where: { $0.id == id }),
           existing.trigger == trigger.trimmingCharacters(in: .whitespacesAndNewlines), existing.text == text {
            editingID = nil
            return true
        }
        do {
            try store.save(trigger: trigger, text: text, replacing: isNew ? nil : id)
            editingID = nil
            message = nil
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }
}
