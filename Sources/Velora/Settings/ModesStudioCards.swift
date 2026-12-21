import AppKit
import SwiftUI

// The cards of one mode's canvas, top to bottom: Style and Shortcut,
// Instructions, Use automatically in, Context, Examples, Test. Each edits
// `vm.draft`; the model saves it (see `ModesViewModel.scheduleAutosave`).

enum ModesMetrics {
    /// Leading and trailing inset of a row inside a `GroupCard` (`GroupRow`'s).
    static let rowInset: CGFloat = 14
    /// The instructions well. Fixed: it never changes with Cleanup.
    static let instructionsHeight: CGFloat = 140
    static let sampleHeight: CGFloat = 76
    static let railWidth: CGFloat = 232
    /// Editor width from which Style and Shortcut sit side by side.
    static let twoColumnWidth: CGFloat = 620
    /// Gap between cards, and between the two columns of the top row.
    static let cardGap: CGFloat = 12
}

/// The raised well a text editor sits in on a card.
private struct EditorWell: ViewModifier {
    let height: CGFloat
    /// Space between the well and whatever holds it.
    let outer: EdgeInsets

    func body(content: Content) -> some View {
        content
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(VeloraSpacing.xs)
            .frame(height: height)
            // An overlay scroller: no empty gutter beside text that fits.
            .background(EditorScrollerStyle())
            .veloraWell()
            .padding(outer)
    }
}

/// Puts the text editor it sits behind on overlay scrollers. The editor's
/// `NSScrollView` is no ancestor of this view, so it is the smallest scroll
/// view in the window that contains this view's centre (the editor's own).
private struct EditorScrollerStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Anchor() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Anchor)?.apply() }

    private final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        override func layout() { super.layout(); apply() }

        /// The editor's scroll view may not exist on the first pass, so look
        /// again once SwiftUI has built it.
        func apply() {
            applyNow()
            for delay in [0.05, 0.2, 0.5, 0.9, 2.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.applyNow() }
            }
        }

        private func applyNow() {
            guard let content = window?.contentView else { return }
            let centre = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
            func scrollViews(in view: NSView) -> [NSScrollView] {
                ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
            }
            let editor = scrollViews(in: content)
                .filter { $0.convert($0.bounds, to: nil).contains(centre) }
                .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
            if let editor, editor.scrollerStyle != .overlay {
                editor.scrollerStyle = .overlay
                // Already laid out with a legacy scroller: take its gutter back.
                editor.tile()
                editor.needsLayout = true
                editor.needsDisplay = true
            }
        }
    }
}

private extension View {
    func editorWell(height: CGFloat, outer: EdgeInsets = EdgeInsets()) -> some View {
        modifier(EditorWell(height: height, outer: outer))
    }
}

// MARK: - Card surface and the two-column top row

/// A card whose body fills its height, so Style and Shortcut stand level in
/// the top row. A `GroupCard` hugs its content; this one stretches.
struct StudioCard<Content: View>: View {
    let header: String
    var caption: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                CardHeaderLabel(L10n.text(header))
                if let caption {
                    Spacer(minLength: VeloraSpacing.s)
                    Text(caption)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink3)
                        .lineLimit(1)
                }
            }
            .frame(height: 16)
            .padding(.top, 12)
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.bottom, 4)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .veloraCard()
    }
}

/// Style and Shortcut side by side from `twoColumnWidth` up, level in height;
/// stacked, full width, below it.
struct ModeTopRow: Layout {
    private func columns(for width: CGFloat) -> Bool { width >= ModesMetrics.twoColumnWidth }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? ModesMetrics.twoColumnWidth
        if columns(for: width) {
            let column = (width - ModesMetrics.cardGap) / 2
            let tallest = subviews.map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }.max() ?? 0
            return CGSize(width: width, height: tallest)
        }
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + ModesMetrics.cardGap * CGFloat(max(0, heights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if columns(for: bounds.width) {
            let column = (bounds.width - ModesMetrics.cardGap) / 2
            for (index, subview) in subviews.enumerated() {
                subview.place(
                    at: CGPoint(x: bounds.minX + CGFloat(index) * (column + ModesMetrics.cardGap), y: bounds.minY),
                    proposal: ProposedViewSize(width: column, height: bounds.height))
            }
        } else {
            var y = bounds.minY
            for subview in subviews {
                let height = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
                y += height + ModesMetrics.cardGap
            }
        }
    }
}

// MARK: - Style

struct ModeStyleCard: View {
    @ObservedObject var vm: ModesViewModel

    private static let cleanupLevels: [(value: String, title: String, line: String)] = [
        ("off", "Off", "Inserts your words exactly as spoken."),
        ("light", "Light", "Fixes punctuation and removes fillers."),
        ("full", "Full", "Also tidies sentences and structure."),
    ]

    private static let optionTitles: [String: String] = [
        "instruction": "Write as a prompt",
        "exact_identifiers": "Keep commands exact",
        "literal_symbols": "Spoken symbols",
    ]

    /// Code and Agent modes get the three switches.
    static func showsOptions(_ kind: String) -> Bool { kind == "code" || kind == "agent" }

    var body: some View {
        let off = vm.draft.formatting == "off"
        StudioCard(
            header: "Style",
            caption: Self.showsOptions(vm.draft.kind)
                ? L10n.format("%@ options", L10n.text(vm.draft.tagLabel))
                : L10n.text("How much Velora changes")
        ) {
            VStack(alignment: .leading, spacing: 10) {
                pair("Cleanup") {
                    VeloraSegmented(
                        L10n.text("Cleanup"), selection: $vm.draft.formatting,
                        options: Self.cleanupLevels.map { ($0.value, L10n.text($0.title)) })
                }
                // One line in every state, so the card never changes height.
                Text(L10n.text(Self.cleanupLevels.first { $0.value == vm.draft.formatting }?.line
                               ?? Self.cleanupLevels[1].line))
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeloraPanel.ink2)
                    .lineLimit(1)
                    .frame(height: 15, alignment: .leading)
                pair("Tone") {
                    VeloraSegmented(
                        L10n.text("Tone"), selection: $vm.draft.tone,
                        options: Mode.tones.map { ($0, L10n.text($0.capitalized)) })
                    .disabled(off)
                }
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, VeloraSpacing.s)
            .padding(.bottom, ModesMetrics.rowInset)

            if Self.showsOptions(vm.draft.kind) {
                ForEach(Mode.optionKeys, id: \.self) { key in
                    GroupDivider()
                    SettingsToggleRow(
                        title: Self.optionTitles[key] ?? key,
                        isOn: Binding(
                            get: { vm.draft.option(key) },
                            set: { on in
                                if on { vm.draft.options[key] = true }
                                else { vm.draft.options.removeValue(forKey: key) }
                            }),
                        disabled: off)
                }
            }
        }
    }

    /// A 62 pt label column in secondary ink, then its control.
    private func pair<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(L10n.text(label))
                .font(.system(size: 12.5))
                .foregroundStyle(VeloraPanel.ink2)
                .frame(width: 62, alignment: .leading)
            control()
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Shortcut

struct ModeShortcutCard: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        let name = vm.draft.name.isEmpty ? vm.selectedName ?? "" : vm.draft.name
        StudioCard(header: "Shortcut") {
            HStack(alignment: .center, spacing: VeloraSpacing.s) {
                // The recorder is a compact 130 pt well; a long mode name truncates in the middle.
                Text(L10n.format("Start recording in %@", name))
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: VeloraSpacing.xs) {
                    ModeShortcutField(
                        hotkey: vm.draft.shortcut.flatMap(Hotkey.init(modeShortcut:)),
                        feature: L10n.format("%@ mode", name),
                        pick: { vm.setShortcut($0) })
                        .frame(width: 130)
                    if vm.draft.shortcut != nil {
                        Button { vm.setShortcut(nil) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(VeloraPanel.ink3)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.text("Remove shortcut"))
                        .accessibilityLabel(L10n.text("Remove shortcut"))
                    }
                }
                .fixedSize()
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.s)
            .frame(minHeight: 44)

            if let note = vm.shortcutNote {
                SettingsFooter(note)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ModesMetrics.rowInset)
                    .padding(.bottom, VeloraSpacing.s)
            }
            GroupDivider()
            SettingsToggleRow(title: "Send after insert (↵)", isOn: $vm.draft.autoSend)
        }
    }
}

/// The shared recorder, with a "Not set" face while the mode has no
/// shortcut. The recorder itself always holds a key, so it sits invisible
/// under the face and takes the click; its own field shows while it listens.
struct ModeShortcutField: View {
    let hotkey: Hotkey?
    let feature: String
    let pick: (Hotkey) -> Bool

    @State private var capturing = false

    var body: some View {
        let unset = hotkey == nil
        HotkeyRecorderView(
            hotkey: Binding(
                get: { hotkey ?? .f19 },
                set: { _ = pick($0) }),
            showsQuickPicks: false, feature: feature)
            .opacity(unset && !capturing ? 0 : 1)
            .overlay {
                if unset && !capturing {
                    Text(L10n.text("Not set"))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(VeloraPanel.ink3)
                        .frame(width: 130)
                        .padding(.vertical, 6)
                        .veloraWell()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .veloraHotkeyRecordingActive)) { note in
                capturing = (note.object as? Bool) ?? false
            }
    }
}

// MARK: - Instructions

struct ModeInstructionsCard: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        let off = vm.draft.formatting == "off"
        let count = vm.draft.prompt.count
        GroupCard(
            header: L10n.text("Instructions"),
            headerCaption: L10n.format(
                count == 1 ? "%@ character · saved as you type" : "%@ characters · saved as you type",
                count.formatted())
        ) {
            TextEditor(text: $vm.draft.prompt)
                .editorWell(
                    height: ModesMetrics.instructionsHeight,
                    outer: EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                .disabled(off)
                .opacity(off ? 0.45 : 1)
                .accessibilityLabel(L10n.text("Instructions"))
            // One line in both states, so the card never changes height.
            HStack(spacing: 4) {
                if off { Image(systemName: "lock.fill").font(.system(size: 9)) }
                Text(L10n.text(off
                               ? "Instructions aren't used while Cleanup is off."
                               : "How Velora should write in this mode."))
                    .lineLimit(1)
            }
            .font(.system(size: 12))
            .foregroundStyle(VeloraPanel.ink3)
            .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16, alignment: .leading)
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.bottom, VeloraSpacing.s + 2)
        }
    }
}

// MARK: - Examples

struct ModeExamplesCard: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        let full = vm.draft.examples.count >= Mode.maximumExamples
        GroupCard(
            header: L10n.text("Examples"),
            headerCaption: L10n.format("Show, don't describe · %@ of 8", String(vm.draft.examples.count))
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if vm.draft.examples.isEmpty {
                    Text(L10n.text("Show Velora what you say and the output you want."))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .padding(.bottom, VeloraSpacing.s)
                }
                ForEach($vm.draft.examples) { $example in
                    if example.id != vm.draft.examples.first?.id { GroupDivider().padding(.horizontal, -ModesMetrics.rowInset) }
                    pair($example)
                        .padding(.vertical, VeloraSpacing.s)
                }
                Button { vm.draft.examples.append(Mode.Example(input: "", output: "")) } label: {
                    Label(L10n.text("Add example"), systemImage: "plus")
                }
                .buttonStyle(.capsule)
                .disabled(full)
                .padding(.top, vm.draft.examples.isEmpty ? 0 : VeloraSpacing.xs)
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.bottom, ModesMetrics.rowInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// What you said, an arrow, what you want, and a remove button.
    private func pair(_ example: Binding<Mode.Example>) -> some View {
        HStack(alignment: .center, spacing: VeloraSpacing.s) {
            field(L10n.text("Spoken"), prompt: L10n.text("What you said"), text: example.input)
            Image(systemName: "arrow.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(VeloraPanel.ink3)
                .frame(width: 14)
                .accessibilityHidden(true)
            field(L10n.text("Output"), prompt: L10n.text("What you want"), text: example.output)
            Button {
                let id = example.wrappedValue.id
                vm.draft.examples.removeAll { $0.id == id }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeloraPanel.ink3)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(VeloraPanel.selection))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("Remove example"))
            .accessibilityLabel(L10n.text("Remove example"))
        }
        // The two boxes stand level, whichever holds more lines.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        TextField(label, text: text, prompt: Text(prompt), axis: .vertical)
            .labelsHidden()
            .lineLimit(2...5)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: .infinity, alignment: .topLeading)
            .veloraWell()
            .accessibilityLabel(label)
    }
}

// MARK: - Use automatically in

struct ModeRulesCard: View {
    @ObservedObject var vm: ModesViewModel
    @State private var showsPicker = false
    @State private var catalog: [CatalogApp] = []

    var body: some View {
        GroupCard(
            header: L10n.text("Use automatically in"),
            headerCaption: vm.isDefaultMode
                ? L10n.text("Default covers everything no other mode claims")
                : L10n.text("Sites win over apps"),
            footer: vm.moveNote ?? L10n.text("An app or site belongs to one mode. Adding it here moves it.")
        ) {
            ChipFlow {
                ForEach(vm.draft.apps, id: \.self) { bundleID in
                    RuleChip(
                        kind: .app(bundleID: bundleID, installed: AppIcon.image(forBundleID: bundleID) != nil),
                        title: ModesAppCatalog.name(for: bundleID),
                        onRemove: { vm.remove(app: bundleID) })
                }
                ForEach(vm.draft.sites, id: \.self) { site in
                    RuleChip(kind: .site, title: site, onRemove: { vm.remove(site: site) })
                }
                Button { showsPicker = true } label: { AddRuleChip() }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showsPicker, arrowEdge: .bottom) { picker }
                    .accessibilityLabel(L10n.text("Add app or site"))
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, VeloraSpacing.xs)
            .padding(.bottom, ModesMetrics.rowInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(VeloraMotion.quick, value: vm.draft.apps)
        .animation(VeloraMotion.quick, value: vm.draft.sites)
    }

    private var picker: some View {
        AddRuleList(
            apps: catalog,
            ownerOfApp: { vm.owner(ofApp: $0) },
            ownerOfSite: { vm.owner(ofSite: $0) },
            hasApp: { id in vm.draft.apps.contains { $0.caseInsensitiveCompare(id) == .orderedSame } },
            hasSite: { site in Mode.normalizedSite(site).map { vm.draft.sites.contains($0) } ?? false },
            onAddApp: { app in
                if vm.assign(app: app.bundleID) { showsPicker = false }
            },
            onAddSite: { site in
                if vm.assign(site: site) { showsPicker = false }
            })
            .task {
                if catalog.isEmpty { catalog = await Task.detached { ModesAppCatalog.installed() }.value }
            }
    }
}

// MARK: - Context

struct ModeContextCard: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        let off = vm.draft.formatting == "off"
        GroupCard(
            header: L10n.text("Context"),
            headerCaption: L10n.text("What the model sees besides your words")
        ) {
            HStack(alignment: .top, spacing: 8) {
                tile("Active app", symbol: "macwindow", detail: "App, window title, field you are in",
                     isOn: $vm.draft.contextActiveApp)
                tile("Selection", symbol: "text.cursor", detail: "Text you had selected",
                     isOn: $vm.draft.contextSelection)
                tile("Clipboard", symbol: "doc.on.clipboard", detail: "Only if copied in the last 3 s",
                     isOn: $vm.draft.contextClipboard)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, VeloraSpacing.xs)
            .padding(.bottom, ModesMetrics.rowInset)
            .disabled(off)
            .opacity(off ? 0.5 : 1)
        }
    }

    /// One switch drawn as a card: accent border, soft fill and a lit dot when on.
    private func tile(_ title: String, symbol: String, detail: String, isOn: Binding<Bool>) -> some View {
        let on = isOn.wrappedValue
        return Button { isOn.wrappedValue.toggle() } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(on ? VeloraBrand.accent : VeloraPanel.ink2)
                    Text(L10n.text(title))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Circle()
                        .fill(on ? VeloraBrand.accent : VeloraPanel.hairlineStrong)
                        .frame(width: 8, height: 8)
                }
                Text(L10n.text(detail))
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeloraPanel.ink2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(on ? VeloraPanel.accentSoft : VeloraPanel.card))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(on ? VeloraBrand.accent : VeloraPanel.hairlineStrong, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(title))
        .accessibilityValue(L10n.text(on ? "On" : "Off"))
        .accessibilityHint(L10n.text(detail))
        .accessibilityAddTraits(.isToggle)
    }
}

// MARK: - Test

struct ModeTestCard: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        let sample = vm.previewInput.trimmingCharacters(in: .whitespacesAndNewlines)
        GroupCard(
            header: L10n.text("Test"),
            headerCaption: L10n.text("Runs without saving or pasting")
        ) {
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                TextEditor(text: $vm.previewInput)
                    .editorWell(height: ModesMetrics.sampleHeight)
                    .overlay(alignment: .topLeading) {
                        if vm.previewInput.isEmpty {
                            Text(L10n.text("Type or paste something you would say"))
                                .font(.body)
                                .foregroundStyle(VeloraPanel.ink3)
                                .padding(.leading, 9)
                                .padding(.top, 4)
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel(L10n.text("Sample to test"))
                HStack(spacing: VeloraSpacing.s) {
                    if vm.isPreviewing {
                        Button(L10n.text("Stop")) { vm.invalidatePreview() }
                            .buttonStyle(.capsule)
                        ProgressView().controlSize(.small)
                    } else {
                        Button { vm.previewDraft() } label: {
                            Label(L10n.text("Run"), systemImage: "play.fill")
                        }
                        .buttonStyle(.primaryCapsule)
                        .disabled(sample.isEmpty)
                    }
                    Spacer()
                    if let result = vm.previewResult {
                        Button(L10n.text("Copy")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(result.text, forType: .string)
                        }
                        .buttonStyle(.capsule)
                        Button(L10n.text("Save as example")) { vm.saveResultAsExample() }
                            .buttonStyle(.capsule)
                            .disabled(vm.draft.examples.count >= Mode.maximumExamples)
                    }
                }
                if let error = vm.previewError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(VeloraStatus.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(L10n.format("Test failed: %@", error))
                }
                if let result = vm.previewResult {
                    Text(result.text)
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .veloraWell(radius: 9)
                        .accessibilityLabel(L10n.text("Test output"))
                    Text(result.explanation)
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink3)
                }
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, VeloraSpacing.xs)
            .padding(.bottom, ModesMetrics.rowInset)
        }
    }
}
