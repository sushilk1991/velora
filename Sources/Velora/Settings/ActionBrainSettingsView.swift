import SwiftUI

/// Which model plans actions, and, for Ollama, which model on which server.
struct ActionBrainRows: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @Binding var brain: ActionBrain
    var query: EngineQuery = .shared

    @State private var ollama: WritingBackendDetection?
    @State private var modelText = ""
    @State private var hostText = ""
    @FocusState private var focused: Field?

    private enum Field { case model, host }

    var body: some View {
        Group {
            GroupRow(
                label: L10n.text("Action planner"),
                sub: L10n.text(Self.note(for: brain))
            ) {
                CapsuleOptionMenu(
                    L10n.text("Action planner"),
                    value: brain.backend.title,
                    selection: $brain.backend,
                    items: ActionBrain.Backend.allCases.map { CapsuleMenuItem($0, title: $0.title) })
            }
            if brain.backend == .ollama {
                GroupDivider()
                GroupRow(
                    label: L10n.text("Ollama model"),
                    sub: ollama?.ollamaRunning == false && brain.ollamaHost == ActionBrain.defaultOllamaHost
                        ? L10n.text("Ollama isn\u{2019}t running.") : nil
                ) {
                    HStack(spacing: VeloraSpacing.s) {
                        field($modelText, .model, L10n.text("Ollama model"), ActionBrain.defaultOllamaModel)
                        if let ollama, !ollama.models.isEmpty {
                            CapsuleOptionMenu(
                                L10n.text("Choose a model"), title: L10n.text("Choose"),
                                items: WritingBackendView<EmptyView>.ollamaItems(
                                    ollama, selected: brain.ollamaModel),
                                selected: brain.ollamaModel
                            ) {
                                brain.ollamaModel = $0
                                modelText = $0
                            }
                        }
                    }
                }
                GroupDivider()
                GroupRow(label: L10n.text("Ollama server")) {
                    field($hostText, .host, L10n.text("Ollama server"), ActionBrain.defaultOllamaHost)
                }
            }
        }
        .onAppear {
            refill()
            if brain.backend == .ollama { detect() }
        }
        .onChange(of: brain) { old, new in
            refill()
            if new.backend == .ollama, old.backend != .ollama { detect() }
        }
        .onChange(of: focused) { save() }
    }

    /// Where the words on screen go. Always shown, next to the choice.
    static func note(for brain: ActionBrain) -> String {
        switch brain.backend {
        case .local: return "Plans on this Mac. Nothing leaves it."
        case .ollama where !brain.isRemote: return "Plans in Ollama on this Mac. Nothing leaves it."
        case .ollama: return "Sends your command and the text on screen to the Ollama server. No audio or pictures."
        case .claude, .codex, .pi:
            return "Sends your command and the text on screen through that tool\u{2019}s account. No audio or pictures."
        }
    }

    private func field(
        _ text: Binding<String>, _ which: Field, _ label: String, _ prompt: String
    ) -> some View {
        TextField(label, text: text, prompt: Text(prompt))
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(width: 250, height: 28)
            .veloraWell()
            .focused($focused, equals: which)
            .onSubmit(save)
            .accessibilityLabel(label)
    }

    /// Text that is not a model name or a server address goes back to what
    /// was saved.
    private func save() {
        var next = brain
        next.ollamaModel = ActionBrain.cleanModel(modelText) ?? brain.ollamaModel
        next.ollamaHost = ActionBrain.cleanHost(hostText) ?? brain.ollamaHost
        if next != brain { brain = next }
        if focused == nil { refill() }
    }

    private func refill() {
        modelText = brain.ollamaModel
        hostText = brain.ollamaHost
    }

    private func detect() {
        query.ask(["cmd": "detect_cleanup_backends"]) { reply in
            ollama = reply.map(WritingBackendDetection.init(reply:))
        }
    }
}

/// The last few actions: what was asked, how it ended, how long the model
/// took, and each step.
struct ActionTraceRows: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    let load: () -> [ActionTrace]

    private let expanded: Bool
    @State private var traces: [ActionTrace] = []
    @State private var open: String?

    init(load: @escaping () -> [ActionTrace], expanded: Bool = false, open: String? = nil) {
        self.load = load
        self.expanded = expanded
        _open = State(initialValue: open)
    }

    var body: some View {
        SettingsDisclosureRow(
            title: "Recent actions",
            subtitle: "What each one did, step by step. Kept on this Mac for 14 days.",
            expanded: expanded
        ) {
            VStack(alignment: .leading, spacing: VeloraSpacing.m) {
                if traces.isEmpty {
                    Text(L10n.text("No actions yet."))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                }
                ForEach(traces) { row($0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear { traces = load() }
        }
    }

    private func row(_ trace: ActionTrace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open = open == trace.id ? nil : trace.id } label: {
                HStack(alignment: .firstTextBaseline, spacing: VeloraSpacing.s) {
                    Image(systemName: trace.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(trace.failed ? VeloraStatus.warningText : VeloraPanel.ink2)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text(trace.command)
                        .font(.system(size: 12.5))
                        .lineLimit(open == trace.id ? 4 : 1)
                    Spacer(minLength: VeloraSpacing.s)
                    Text(trace.timing)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeloraPanel.ink2)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(trace.command), \(trace.outcome), \(trace.timing)")
            .accessibilityAddTraits(.isButton)
            if open == trace.id {
                VStack(alignment: .leading, spacing: 3) {
                    Text(trace.outcome)
                    if !trace.planning.isEmpty { Text(trace.planning) }
                    ForEach(Array(trace.steps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(step)")
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(VeloraPanel.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14 + VeloraSpacing.s)
            }
        }
    }
}
