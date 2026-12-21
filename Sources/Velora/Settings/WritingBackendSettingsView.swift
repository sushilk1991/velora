import SwiftUI

/// The engine's `cleanup_backends` reply, parsed once at the boundary.
struct WritingBackendDetection: Equatable {
    struct OllamaModel: Equatable, Identifiable {
        let name: String
        let cloud: Bool
        /// Bytes on disk; a cloud model carries only its manifest.
        let size: Int64
        var id: String { name }
    }

    struct CLITool: Equatable, Identifiable {
        let name: String
        let path: String
        var id: String { name }

        /// What the tool calls itself. The engine's `pi` stays lowercase.
        var title: String {
            switch name {
            case "claude": return "Claude"
            case "codex": return "Codex"
            case "gemini": return "Gemini"
            default: return name
            }
        }
    }

    var ollamaRunning: Bool
    var recommended: String?
    var models: [OllamaModel]
    var clis: [CLITool]

    init(ollamaRunning: Bool, recommended: String?, models: [OllamaModel], clis: [CLITool]) {
        self.ollamaRunning = ollamaRunning
        self.recommended = recommended
        self.models = models
        self.clis = clis
    }

    init(reply: [String: Any]) {
        let ollama = reply["ollama"] as? [String: Any] ?? [:]
        ollamaRunning = ollama["available"] as? Bool ?? false
        recommended = (ollama["recommended"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        models = (ollama["models"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
            return OllamaModel(
                name: name, cloud: entry["cloud"] as? Bool ?? false,
                size: (entry["size"] as? NSNumber)?.int64Value ?? 0)
        }
        clis = (reply["clis"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let name = entry["name"] as? String,
                  AppConfig.WritingBackend.clis.contains(name) else { return nil }
            return CLITool(name: name, path: entry["path"] as? String ?? "")
        }
    }
}

/// Smart Writing's backend choice, detection and Speed Test. The view reads
/// the saved choice from config.json every time it appears (the owner edits
/// that file by hand). Config is written only by an explicit user step: On
/// Mac, a local Ollama model, or "Turn On" for a target that sends text off
/// this Mac (a cloud model or a CLI). A segment click, a menu pick, a
/// detection reply, a Refresh and a Speed Test never switch dictation to one.
final class WritingBackendModel: ObservableObject {
    enum Choice: String, CaseIterable, Identifiable {
        case local, ollama, cli
        var id: String { rawValue }

        var title: String {
            switch self {
            case .local: return L10n.text("On Mac")
            case .ollama: return "Ollama"
            case .cli: return "CLI"
            }
        }
    }

    enum SpeedTest: Equatable {
        case idle
        case running
        case done(time: String, sample: String)
        case failed(String)
    }

    @Published private(set) var saved: AppConfig.WritingBackend
    @Published private(set) var detection: WritingBackendDetection?
    @Published private(set) var detecting = false
    @Published private(set) var viewed: Choice
    @Published private(set) var speedTest: SpeedTest = .idle

    private let config: AppConfig
    private let query: EngineQuery
    private let reload: () -> Void
    private var detectionRequest: String?
    private var speedTestRequest: String?
    private var hasDetected = false
    /// Menu picks made on this appearance and not yet turned on.
    private var pickedOllama: String?
    private var pickedCLI: String?

    init(
        config: AppConfig = .shared,
        query: EngineQuery = .shared,
        reload: @escaping () -> Void = { EngineQuery.shared.supervisor?.send(["cmd": "reload_config"]) }
    ) {
        self.config = config
        self.query = query
        self.reload = reload
        let current = config.writingBackend
        saved = current
        viewed = Choice(rawValue: current.backend) ?? .local
    }

    deinit {
        query.cancel(detectionRequest)
        query.cancel(speedTestRequest)
    }

    // MARK: Lifecycle

    /// Re-reads config.json; detects only the first time.
    func appear() {
        saved = config.writingBackend
        viewed = Choice(rawValue: saved.backend) ?? .local
        pickedOllama = nil
        pickedCLI = nil
        speedTest = .idle
        if !hasDetected { detect() }
    }

    /// Leaving discards anything picked and not turned on.
    func disappear() {
        pickedOllama = nil
        pickedCLI = nil
        query.cancel(speedTestRequest)
        speedTestRequest = nil
        if speedTest == .running { speedTest = .idle }
    }

    func detect() {
        hasDetected = true
        detecting = true
        query.cancel(detectionRequest)
        detectionRequest = query.ask(["cmd": "detect_cleanup_backends"]) { [weak self] reply in
            guard let self else { return }
            self.detecting = false
            self.detectionRequest = nil
            guard let reply else { return }
            self.detection = WritingBackendDetection(reply: reply)
        }
        if detectionRequest == nil { detecting = false }
    }

    // MARK: What the menus show

    /// The model picked this appearance, else the saved one, else the
    /// engine's recommendation (the cloud model first when it is pulled).
    var ollamaSelection: String? {
        if let pickedOllama { return pickedOllama }
        if !saved.ollamaModel.isEmpty { return saved.ollamaModel }
        return detection?.recommended
    }

    var ollamaSelectionIsCloud: Bool {
        guard let name = ollamaSelection else { return false }
        if let known = detection?.models.first(where: { $0.name == name }) { return known.cloud }
        return name.hasSuffix("cloud") || name.contains("-cloud") || name.contains(":cloud")
    }

    /// The tool picked this appearance, else the saved one, else the first
    /// installed; only ever one that is installed.
    var cliSelection: WritingBackendDetection.CLITool? {
        guard let clis = detection?.clis, !clis.isEmpty else { return nil }
        return clis.first { $0.name == pickedCLI } ?? clis.first { $0.name == saved.cli } ?? clis.first
    }

    /// Where the viewed target runs, always visible while one is selected:
    /// the cloud and CLI lines say the text leaves this Mac.
    var targetLine: (text: String, symbol: String)? {
        switch viewed {
        case .local:
            return nil
        case .ollama:
            guard detection?.ollamaRunning != false, ollamaSelection != nil else { return nil }
            return ollamaSelectionIsCloud
                ? (L10n.text("Sends your dictated text to Ollama Cloud. Audio stays on this Mac."), "icloud")
                : (L10n.text("Runs in Ollama on this Mac."), "desktopcomputer")
        case .cli:
            guard let tool = cliSelection else { return nil }
            return (L10n.format("Sends your dictated text to %@. Audio stays on this Mac.", tool.title),
                    "arrow.up.right.square")
        }
    }

    /// The viewed target is what dictation uses now.
    var isOn: Bool {
        guard saved.backend == viewed.rawValue else { return false }
        switch viewed {
        case .local: return true
        case .ollama: return ollamaSelection == saved.ollamaModel
        case .cli: return cliSelection?.name == saved.cli
        }
    }

    /// A selected target that is not in use yet waits for "Turn On".
    var showsTurnOn: Bool { targetLine != nil && !isOn }

    /// While a different target is selected, what dictation still uses.
    var inUseNote: String? {
        guard showsTurnOn else { return nil }
        switch saved.backend {
        case Choice.ollama.rawValue where !saved.ollamaModel.isEmpty:
            return L10n.format("Using %@ until you turn this on.", saved.ollamaModel)
        case Choice.cli.rawValue:
            let title = detection?.clis.first { $0.name == saved.cli }?.title ?? saved.cli
            return L10n.format("Using %@ until you turn this on.", title)
        default:
            return nil
        }
    }

    // MARK: Picking

    /// On Mac saves at once. Ollama and CLI only change what the card shows,
    /// except a local Ollama model, which saves because nothing leaves the Mac.
    func choose(_ choice: Choice) {
        guard choice != viewed else { return }
        viewed = choice
        speedTest = .idle
        query.cancel(speedTestRequest)
        speedTestRequest = nil
        switch choice {
        case .local: save(backend: .local)
        case .ollama: saveIfOnMac()
        case .cli: break
        }
    }

    func chooseOllama(model: String) {
        pickedOllama = model
        speedTest = .idle
        saveIfOnMac()
    }

    func chooseCLI(_ name: String) {
        pickedCLI = name
        speedTest = .idle
    }

    /// The one write for a target that sends text off this Mac.
    func turnOn() {
        guard showsTurnOn else { return }
        save(backend: viewed)
    }

    private func saveIfOnMac() {
        guard viewed == .ollama, detection?.ollamaRunning == true,
              ollamaSelection != nil, !ollamaSelectionIsCloud else { return }
        save(backend: .ollama)
    }

    private func save(backend choice: Choice) {
        var value = saved
        value.backend = choice.rawValue
        switch choice {
        case .local: break
        case .ollama:
            guard let model = ollamaSelection else { return }
            value.ollamaModel = model
        case .cli:
            guard let tool = cliSelection else { return }
            value.cli = tool.name
        }
        guard value != saved else { return }
        config.writingBackend = value
        saved = config.writingBackend
        reload()
    }

    // MARK: Speed Test

    /// Whether the viewed backend has something to time.
    var canRunSpeedTest: Bool {
        switch viewed {
        case .local: return true
        case .ollama: return detection?.ollamaRunning == true && ollamaSelection != nil
        case .cli: return cliSelection != nil
        }
    }

    /// Times one sample on the viewed backend. Saves nothing.
    func runSpeedTest() {
        guard speedTest != .running, canRunSpeedTest else { return }
        var command: [String: Any] = ["cmd": "benchmark_cleanup", "backend": viewed.rawValue]
        switch viewed {
        case .local: break
        case .ollama: command["model"] = ollamaSelection ?? ""
        case .cli: command["model"] = cliSelection?.name ?? ""
        }
        let backend = viewed
        let toolTitle = cliSelection?.title
        speedTest = .running
        speedTestRequest = query.ask(command, timeout: 45) { [weak self] reply in
            guard let self else { return }
            self.speedTestRequest = nil
            self.speedTest = Self.outcome(reply, backend: backend, toolTitle: toolTitle)
        }
        if speedTestRequest == nil { speedTest = Self.outcome(nil, backend: backend, toolTitle: toolTitle) }
    }

    static func outcome(_ reply: [String: Any]?, backend: Choice, toolTitle: String?) -> SpeedTest {
        guard let reply else { return .failed(L10n.text("Timed out")) }
        if reply["ok"] as? Bool == true {
            let ms = (reply["ms"] as? NSNumber)?.doubleValue ?? 0
            let sample = (reply["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .done(time: duration(ms: ms), sample: sample)
        }
        return .failed(plainReason(reply["error"] as? String, backend: backend, toolTitle: toolTitle))
    }

    /// "0.7 s", "12 s". Never a bare millisecond count.
    static func duration(ms: Double) -> String {
        let seconds = ms / 1000
        if seconds < 0.05 { return "<0.1 s" }
        if seconds < 10 { return String(format: "%.1f s", seconds) }
        return String(format: "%.0f s", seconds)
    }

    /// The engine reports codes ("timeout", "error:ConnectionError"); the
    /// person gets a sentence, never the code.
    static func plainReason(_ code: String?, backend: Choice, toolTitle: String?) -> String {
        guard let code, !code.isEmpty else { return L10n.text("Didn\u{2019}t respond") }
        switch code {
        case "timeout", "cancelled": return L10n.text("Timed out")
        case "cli_not_found": return L10n.format("%@ isn\u{2019}t installed", toolTitle ?? L10n.text("The tool"))
        case "ollama_no_model": return L10n.text("No model selected")
        case "empty_output": return L10n.text("Returned nothing")
        default: break
        }
        if code.hasPrefix("error:") {
            return backend == .local
                ? L10n.text("The writing model didn\u{2019}t respond")
                : L10n.text("Not signed in or not responding")
        }
        // The engine words its own busy and not-ready messages for people.
        if code.contains(" "), !code.contains("("), code.count < 80 { return code }
        return L10n.text("Didn\u{2019}t respond")
    }
}

/// The Smart Writing backend: On Mac, Ollama, or an installed CLI, with the
/// detected models, the privacy line and the Speed Test.
struct WritingBackendView<Local: View>: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var backend: WritingBackendModel
    let localStateCaption: String
    private let local: Local

    init(
        backend: WritingBackendModel, localStateCaption: String,
        @ViewBuilder local: () -> Local
    ) {
        self.backend = backend
        self.localStateCaption = localStateCaption
        self.local = local()
    }

    var body: some View {
        GroupCard(
            header: L10n.text("Writing backend"),
            headerLink: backend.viewed == .local ? nil : (
                backend.detecting ? L10n.text("Checking…") : L10n.text("Refresh"),
                { if !backend.detecting { backend.detect() } }),
            headerCaption: backend.viewed == .local ? localStateCaption : nil
        ) {
            GroupRow(label: L10n.text("Runs on")) {
                VeloraSegmented(
                    L10n.text("Runs on"),
                    selection: Binding(get: { backend.viewed }, set: { backend.choose($0) }),
                    options: WritingBackendModel.Choice.allCases.map { ($0, $0.title) })
            }
            switch backend.viewed {
            case .local:
                local
            case .ollama:
                ollamaRows
            case .cli:
                cliRows
            }
            if backend.viewed != .local {
                if let line = backend.targetLine {
                    GroupDivider()
                    targetRow(line)
                }
                GroupDivider()
                noteRow(L10n.text("If it\u{2019}s slow or unavailable, Velora cleans up on this Mac instead."))
                GroupDivider()
                speedTestRow
            }
        }
        .onAppear { backend.appear() }
        .onDisappear { backend.disappear() }
    }

    // MARK: Ollama

    @ViewBuilder private var ollamaRows: some View {
        GroupDivider()
        if backend.detection?.ollamaRunning == false {
            noteRow(L10n.text("Ollama isn\u{2019}t running."))
        } else if let detection = backend.detection {
            GroupRow(label: L10n.text("Model")) {
                CapsuleOptionMenu(
                    L10n.text("Ollama model"),
                    title: backend.ollamaSelection ?? L10n.text("Choose a model"),
                    items: Self.ollamaItems(detection, selected: backend.ollamaSelection),
                    selected: backend.ollamaSelection,
                    onSelect: { backend.chooseOllama(model: $0) })
            }
        } else {
            noteRow(backend.detecting
                    ? L10n.text("Looking for Ollama\u{2026}")
                    : L10n.text("Ollama isn\u{2019}t running."))
        }
    }

    /// "Ollama Cloud" then "Ollama Local", each under its own header.
    static func ollamaItems(
        _ detection: WritingBackendDetection, selected: String?
    ) -> [CapsuleMenuItem<String>] {
        var items: [CapsuleMenuItem<String>] = []
        let cloud = detection.models.filter(\.cloud)
        let local = detection.models.filter { !$0.cloud }
        for (index, model) in cloud.enumerated() {
            items.append(CapsuleMenuItem(
                model.name, title: model.name,
                sectionTitle: index == 0 ? L10n.text("Ollama Cloud") : nil))
        }
        for (index, model) in local.enumerated() {
            let size = model.size > 50_000_000
                ? " \u{00B7} " + ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)
                : ""
            items.append(CapsuleMenuItem(
                model.name, title: model.name + size,
                sectionTitle: index == 0 ? L10n.text("Ollama Local") : nil))
        }
        // A model named in config.json by hand that this Ollama doesn't list.
        if let selected, !detection.models.contains(where: { $0.name == selected }) {
            items.append(CapsuleMenuItem(selected, title: selected, sectionTitle: L10n.text("Saved")))
        }
        return items
    }

    // MARK: CLI

    @ViewBuilder private var cliRows: some View {
        GroupDivider()
        if let detection = backend.detection {
            if detection.clis.isEmpty {
                noteRow(L10n.text("No supported CLI found."))
            } else if let tool = backend.cliSelection {
                GroupRow(label: L10n.text("Tool")) {
                    CapsuleOptionMenu(
                        L10n.text("CLI tool"),
                        title: tool.title,
                        items: detection.clis.map { CapsuleMenuItem($0.name, title: $0.title) },
                        selected: tool.name,
                        onSelect: { backend.chooseCLI($0) })
                }
            }
        } else {
            noteRow(backend.detecting
                    ? L10n.text("Looking for installed tools\u{2026}")
                    : L10n.text("No supported CLI found."))
        }
    }

    // MARK: Speed Test

    private var speedTestRow: some View {
        VStack(alignment: .leading, spacing: VeloraSpacing.s) {
            HStack(spacing: VeloraSpacing.m) {
                Text(L10n.text("Speed test")).font(.system(size: 13, weight: .medium))
                Spacer(minLength: VeloraSpacing.s)
                if backend.speedTest == .running {
                    ProgressView().controlSize(.small)
                }
                Button(L10n.text(backend.speedTest == .running ? "Testing\u{2026}" : "Run test")) {
                    backend.runSpeedTest()
                }
                .buttonStyle(.capsule)
                .disabled(backend.speedTest == .running || !backend.canRunSpeedTest)
            }
            switch backend.speedTest {
            case .done(let time, let sample):
                HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                    Text(time)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .foregroundStyle(VeloraStatus.success)
                        .background(Capsule().fill(VeloraStatus.success.opacity(0.14)))
                        .fixedSize()
                    if !sample.isEmpty {
                        Text(sample)
                            .font(.system(size: 12))
                            .foregroundStyle(VeloraPanel.ink2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraStatus.warningText)
            case .idle, .running:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.s)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    /// Where the text goes, with the one switch that turns it on.
    private func targetRow(_ line: (text: String, symbol: String)) -> some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                    Image(systemName: line.symbol)
                        .font(.system(size: 11))
                        .foregroundStyle(VeloraPanel.ink2)
                        .accessibilityHidden(true)
                    Text(line.text)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let inUse = backend.inUseNote {
                    Text(inUse)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .padding(.leading, 17)
                }
            }
            Spacer(minLength: VeloraSpacing.s)
            if backend.showsTurnOn {
                Button(L10n.text("Turn On")) { backend.turnOn() }
                    .buttonStyle(.primaryCapsule)
            } else {
                Label(L10n.text("On"), systemImage: "checkmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeloraPanel.ink2)
                    .labelStyle(.titleAndIcon)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.s)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private func noteRow(_ text: String, symbol: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(VeloraPanel.ink2)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(VeloraPanel.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
