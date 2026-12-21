import AppKit
import Combine
import Foundation
import SwiftUI

/// Support events deliberately have no free-text, transcript, or path field.
enum ActivityKind: String, Codable {
    case engineRestart, engineUnavailable, modelFallback, deliveryBlocked, formattingFailed, meetingIssue
}

struct ActivityItem: Codable, Identifiable, Equatable {
    let id: UUID
    let date: Date
    let kind: ActivityKind
}

final class ActivityStore: ObservableObject {
    static let shared = ActivityStore(url: AppConfig.veloraDirectory.appendingPathComponent("activity.json"),
        enabled: !CommandLine.arguments.contains("--selftest"))
    @Published private(set) var items: [ActivityItem] = []
    private let url: URL
    private let enabled: Bool
    private let writes = DispatchQueue(label: "com.velora.activity", qos: .utility)

    init(url: URL, enabled: Bool = true) {
        self.url = url
        self.enabled = enabled
        if enabled, let data = try? Data(contentsOf: url), data.count <= 100_000,
           let saved = try? JSONDecoder().decode([ActivityItem].self, from: data) {
            items = Array(saved.prefix(200))
        }
    }

    func record(_ kind: ActivityKind, date: Date = Date()) {
        guard enabled else { return }
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.record(kind, date: date) }
            return
        }
        if let latest = items.first, latest.kind == kind, abs(latest.date.timeIntervalSince(date)) < 5 { return }
        items.insert(ActivityItem(id: UUID(), date: date, kind: kind), at: 0)
        items = Array(items.prefix(200))
        persist()
    }

    func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(items)
    }

    private func persist() {
        let snapshot = items
        let url = url
        writes.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { NSLog("Velora: support event persistence failed") }
        }
    }
}

/// Saves the support events as a file. The result shows on the button itself.
struct ExportDiagnosticsButton: View {
    @ObservedObject var store: ActivityStore = .shared
    @State private var result: String?

    var body: some View {
        Button(L10n.text(result ?? "Export diagnostics\u{2026}"), action: export)
            .buttonStyle(.capsule)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Velora diagnostics.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try store.exportData().write(to: url, options: .atomic)
                result = "Exported"
            } catch {
                result = "Couldn\u{2019}t save"
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { result = nil }
        }
    }
}
