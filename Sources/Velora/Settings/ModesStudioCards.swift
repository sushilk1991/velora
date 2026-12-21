import AppKit
import SwiftUI

// The cards of one mode's canvas: Style on the left of the top row, Shortcut
// then Context on its right; then Instructions, Use automatically in,
// Examples and Test, full width. Each edits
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

/// The raised well a text editor sits in on a card: 12 pt of room around the
/// text, radius 10, a hairline that turns accent while the editor has focus.
private struct EditorWell: ViewModifier {
    let height: CGFloat
    /// Space between the well and whatever holds it.
    let outer: EdgeInsets
    @FocusState private var focused: Bool

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .font(.body)
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .focused($focused)
            // The editor keeps about 5 pt of its own inset; this adds the rest.
            .padding(7)
            .frame(height: height)
            // An overlay scroller: no empty gutter beside text that fits.
            .background(EditorScrollerStyle())
            .background(Self.shape.fill(VeloraPanel.raised))
            .overlay(
                Self.shape.strokeBorder(
                    focused ? VeloraBrand.accent : VeloraPanel.hairline,
                    lineWidth: focused ? 1.5 : 1))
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

// MARK: - The top row

/// Style, Shortcut and Context. From `twoColumnWidth` up they sit in two
/// top-aligned columns, each card at its own height, split whichever way
/// leaves the columns closest in height: Style over Shortcut-and-Context when
/// Style is tall (Code, Agent), Style-and-Shortcut over Context when it is
/// short. Below `twoColumnWidth` the three stack, full width.
struct ModeTopRow: Layout {
    private func columns(for width: CGFloat) -> Bool { width >= ModesMetrics.twoColumnWidth }

    private func heights(_ subviews: Subviews, width: CGFloat) -> [CGFloat] {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
    }

    /// The index of the first card of the second column: 1 puts Style alone
    /// on the left, 2 puts Style and Shortcut there.
    private func split(_ h: [CGFloat]) -> Int {
        guard h.count == 3 else { return 1 }
        let gap = ModesMetrics.cardGap
        let alone = abs(h[0] - (h[1] + gap + h[2]))
        let paired = abs((h[0] + gap + h[1]) - h[2])
        return paired < alone ? 2 : 1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? ModesMetrics.twoColumnWidth
        let gap = ModesMetrics.cardGap
        if columns(for: width) {
            let h = heights(subviews, width: (width - gap) / 2)
            let cut = split(h)
            func stack(_ part: ArraySlice<CGFloat>) -> CGFloat {
                part.reduce(0, +) + gap * CGFloat(max(0, part.count - 1))
            }
            return CGSize(width: width, height: max(stack(h[..<cut]), stack(h[cut...])))
        }
        let h = heights(subviews, width: width)
        return CGSize(width: width, height: h.reduce(0, +) + gap * CGFloat(max(0, h.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let gap = ModesMetrics.cardGap
        let stacked = !columns(for: bounds.width)
        let column = stacked ? bounds.width : (bounds.width - gap) / 2
        let h = heights(subviews, width: column)
        let cut = stacked ? Int.max : split(h)
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            if !stacked, index == cut { y = bounds.minY }
            let x = stacked || index < cut ? bounds.minX : bounds.minX + column + gap
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: column, height: h[index]))
            y += h[index] + gap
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
        GroupCard(
            header: L10n.text("Style"),
            headerCaption: Self.showsOptions(vm.draft.kind)
                ? L10n.format("%@ options", L10n.text(vm.draft.tagLabel))
                : L10n.text("How much Velora changes")
        ) {
            // Cleanup: its name and one line on what the level does, the
            // control on the trailing edge. The line has a fixed two-line
            // slot, so the card keeps one height across the three levels.
            HStack(alignment: .center, spacing: VeloraSpacing.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Cleanup")).font(.system(size: 13))
                    Text(L10n.text(Self.cleanupLevels.first { $0.value == vm.draft.formatting }?.line
                                   ?? Self.cleanupLevels[1].line))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .topLeading)
                }
                VeloraSegmented(
                    L10n.text("Cleanup"), selection: $vm.draft.formatting,
                    options: Self.cleanupLevels.map { ($0.value, L10n.text($0.title)) })
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.s + 2)

            GroupDivider()
            // The control dims itself when disabled; the label follows it.
            HStack(spacing: VeloraSpacing.m) {
                Text(L10n.text("Tone"))
                    .font(.system(size: 13))
                    .opacity(off ? 0.5 : 1)
                Spacer(minLength: 0)
                VeloraSegmented(
                    L10n.text("Tone"), selection: $vm.draft.tone,
                    options: Mode.tones.map { ($0, L10n.text($0.capitalized)) })
                .disabled(off)
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.s)
            .frame(minHeight: 44)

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
}

// MARK: - Shortcut

struct ModeShortcutCard: View {
    @ObservedObject var vm: ModesViewModel
    @State private var clearHovered = false

    var body: some View {
        let name = vm.draft.name.isEmpty ? vm.selectedName ?? "" : vm.draft.name
        GroupCard(header: L10n.text("Shortcut"), footer: vm.shortcutNote) {
            HStack(alignment: .center, spacing: VeloraSpacing.s) {
                // The recorder is a compact 130 pt well; a long mode name truncates in the middle.
                Text(L10n.format("Start recording in %@", name))
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: VeloraSpacing.xs) {
                    // The same quiet clear as Settings › Shortcuts, ahead of the caps.
                    if vm.draft.shortcut != nil {
                        Button { vm.setShortcut(nil) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.secondary.opacity(clearHovered ? 0.9 : 0.55))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { clearHovered = $0 }
                        .help(L10n.text("Remove shortcut"))
                        .accessibilityLabel(L10n.text("Remove shortcut"))
                    }
                    // Set caps take their own width, so the clear sits beside them;
                    // the "Not set" well keeps its 130 pt.
                    ModeShortcutField(
                        hotkey: vm.draft.shortcut.flatMap(Hotkey.init(modeShortcut:)),
                        feature: L10n.format("%@ mode", name),
                        pick: { vm.setShortcut($0) })
                        .frame(width: vm.draft.shortcut == nil ? 130 : nil)
                }
                .fixedSize()
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.vertical, VeloraSpacing.s)
            .frame(minHeight: 44)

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
        // The count stays in both states; Off adds why the editor is dimmed.
        let hint = count == 1 ? "%@ character" : "%@ characters"
        GroupCard(
            header: L10n.text("Instructions"),
            headerCaption: L10n.format(
                off ? hint + " · not used while Cleanup is off" : hint + " · saved as you type",
                count.formatted())
        ) {
            TextEditor(text: $vm.draft.prompt)
                .editorWell(
                    height: ModesMetrics.instructionsHeight,
                    outer: EdgeInsets(top: 12, leading: 14, bottom: 14, trailing: 14))
                .disabled(off)
                .opacity(off ? 0.45 : 1)
                .accessibilityLabel(L10n.text("Instructions"))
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
                        .padding(.top, 10)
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
    @State private var expanded = false
    @State private var catalog: [CatalogApp] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A chip added or removed: it grows in from (or shrinks back to) its
    /// own centre as the row reflows around it.
    private var chipTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity)
    }

    var body: some View {
        GroupCard(
            header: L10n.text("Use automatically in"),
            headerCaption: vm.isDefaultMode
                ? L10n.text("Default covers everything no other mode claims")
                : L10n.text("Sites win over apps"),
            footer: vm.moveNote ?? L10n.text("An app or site belongs to one mode. Adding it here moves it.")
        ) {
            let items = ModesRuleChips.ordered(
                apps: vm.draft.apps, sites: vm.draft.sites,
                isInstalled: { AppIcon.image(forBundleID: $0) != nil })
            let (shown, hidden) = ModesRuleChips.visible(items, expanded: expanded)
            ChipFlow {
                ForEach(shown, id: \.self) { item in
                    switch item {
                    case .app(let bundleID):
                        RuleChip(
                            kind: .app(bundleID: bundleID, installed: AppIcon.image(forBundleID: bundleID) != nil),
                            title: ModesAppCatalog.name(for: bundleID),
                            onRemove: { vm.remove(app: bundleID) })
                        .transition(chipTransition)
                    case .site(let site):
                        RuleChip(kind: .site, title: site, onRemove: { vm.remove(site: site) })
                            .transition(chipTransition)
                    }
                }
                if hidden > 0 || expanded && items.count > ModesRuleChips.collapsedLimit {
                    Button { withAnimation(VeloraMotion.quick) { expanded.toggle() } } label: {
                        MoreRulesChip(title: expanded
                                      ? L10n.text("Show fewer")
                                      : L10n.format("+ %@ more", String(hidden)))
                    }
                    .buttonStyle(.pressable(scale: VeloraMotion.pressScale))
                    .accessibilityLabel(expanded
                                        ? L10n.text("Show fewer apps and sites")
                                        : L10n.format("Show %@ more apps and sites", String(hidden)))
                }
                Button { showsPicker = true } label: { AddRuleChip() }
                    .buttonStyle(.plain)
                    .veloraPopover(isPresented: $showsPicker, label: L10n.text("Add app or site")) { picker }
                    .accessibilityLabel(L10n.text("Add app or site"))
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, VeloraSpacing.xs)
            .padding(.bottom, ModesMetrics.rowInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion) ?? VeloraMotion.quick, value: vm.draft.apps)
        .animation(VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion) ?? VeloraMotion.quick, value: vm.draft.sites)
        // Another mode opens collapsed.
        .onChange(of: vm.selectedID) { _, _ in expanded = false }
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
            headerCaption: L10n.text("What the model also sees")
        ) {
            VStack(spacing: 6) {
                row("Active app", symbol: "macwindow", detail: "App, window title, field you are in",
                    isOn: $vm.draft.contextActiveApp)
                row("Selection", symbol: "text.cursor", detail: "Text you had selected",
                    isOn: $vm.draft.contextSelection)
                row("Clipboard", symbol: "doc.on.clipboard", detail: "Only if copied in the last 3 s",
                    isOn: $vm.draft.contextClipboard)
            }
            .padding(.horizontal, ModesMetrics.rowInset)
            .padding(.top, 10)
            .padding(.bottom, ModesMetrics.rowInset)
            .disabled(off)
            .opacity(off ? 0.5 : 1)
        }
    }

    /// One switch drawn as a compact row: accent border, soft fill and a lit
    /// dot when on.
    private func row(_ title: String, symbol: String, detail: String, isOn: Binding<Bool>) -> some View {
        let on = isOn.wrappedValue
        return Button { isOn.wrappedValue.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(on ? VeloraBrand.accent : VeloraPanel.ink2)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.text(title))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(L10n.text(detail))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeloraPanel.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                // The lamp: lit and haloed when on, a small unlit dot when off.
                Circle()
                    .fill(on ? VeloraBrand.accent : VeloraPanel.hairlineStrong)
                    .frame(width: 8, height: 8)
                    .scaleEffect(on ? 1 : 0.75)
                    .shadow(color: VeloraBrand.accent.opacity(on ? 0.55 : 0), radius: 3)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(on ? VeloraPanel.accentSoft : VeloraPanel.card))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(on ? VeloraBrand.accent : VeloraPanel.hairlineStrong, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .animation(VeloraMotion.quick, value: on)
        }
        .buttonStyle(.pressable)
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
