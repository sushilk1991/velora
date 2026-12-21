import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Modes studio: every mode in a rail on the left, the open mode's canvas
/// on the right, a hairline between. No pushed screen and no Save button;
/// edits save as you type (`ModesViewModel.scheduleAutosave`).
///
///     Modes             │ [✎] Work chat  MESSAGE            Saved  ···
///     ┌ rail (232) ───┐ │ Style · Shortcut (two columns, or stacked)
///     │ ✎ Default     │ │ Instructions · Use automatically in · Context
///     │ ✉ Email   ⌃1  │ │ Examples · Test
///     │ + New mode    │ │
///     └───────────────┘ │
struct ModesSettingsView: View {
    @StateObject private var vm: ModesViewModel
    private let selection: MainWindowSelection

    init(
        supervisor: EngineSupervisor?, selection: MainWindowSelection,
        directory: URL = AppConfig.modesDirectory
    ) {
        _vm = StateObject(wrappedValue: ModesViewModel(supervisor: supervisor, directory: directory))
        self.selection = selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let warning = vm.reloadWarning {
                Text(warning)
                    .font(.callout)
                    .foregroundStyle(VeloraPanel.ink2)
                    .textSelection(.enabled)
                    .padding(.bottom, VeloraSpacing.s)
            }
            HStack(alignment: .top, spacing: 0) {
                ModeRail(vm: vm)
                    .frame(width: ModesMetrics.railWidth)
                Rectangle()
                    .fill(VeloraPanel.hairline)
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
                    .accessibilityHidden(true)
                ModeCanvas(vm: vm)
                    .padding(.leading, 22)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert(L10n.text("Couldn't share recipe"), isPresented: Binding(
            get: { vm.recipeError != nil }, set: { if !$0 { vm.recipeError = nil } }
        )) {
            Button(L10n.text("OK"), role: .cancel) { vm.recipeError = nil }
        } message: {
            Text(vm.recipeError ?? "")
        }
        .onAppear {
            // Every pane switch asks the model first (`MainWindowSelection.request`).
            selection.openModes = vm
            if vm.isDirty { vm.scheduleAutosave() }
        }
        // Leaving the pane rebuilds the model: save what can be saved, park
        // what can't (its error line said why), so Quit asks about it.
        .onDisappear {
            vm.invalidatePreview()
            vm.flush()
            if selection.openModes === vm {
                selection.openModes = nil
            }
            vm.park()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            vm.flush()
        }
    }
}

// MARK: - Rail

extension Mode {
    /// The rail and header tile: a built-in's own colour, `custom` otherwise.
    var tileColor: Color {
        kind == "custom" || name.lowercased() == "terminal"
            ? VeloraTileColor.mode(named: name) : VeloraTileColor.mode(named: kind)
    }

    /// The kind tag's word: the default kind is plain dictation.
    var tagLabel: String {
        switch kind {
        case "default": return "Dictation"
        case "custom": return "Custom"
        default: return kind.capitalized
        }
    }
}

/// One row per mode: tile, name, a quiet "3 apps · 2 sites" line, and its
/// shortcut when set. `+ New mode` closes the list.
private struct ModeRail: View {
    @ObservedObject var vm: ModesViewModel
    @State private var showsTemplates = false
    @State private var hoveringNewMode = false
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The open mode's accent wash, which glides between rows.
    @Namespace private var pillSpace

    /// As in the sidebar: the wash glides only in the key window.
    private var selectionAnimation: Animation? {
        controlActiveState == .key ? VeloraMotion.unlessReduced(VeloraMotion.glide, reduceMotion) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneTitle(title: MainPane.modes.title, size: 22)
                .frame(height: WindowShellMetrics.titleHeight, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.bottom, VeloraSpacing.xs)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(vm.modes) { mode in
                        ModeRailRow(
                            mode: shown(mode), selected: mode.id == vm.selectedID,
                            isDefault: mode.name.caseInsensitiveCompare(vm.defaultModeName) == .orderedSame,
                            pillSpace: pillSpace,
                            open: { vm.requestSelect(mode.id) },
                            step: { step(from: mode.id, by: $0) })
                    }
                    .animation(selectionAnimation, value: vm.selectedID)
                    newModeRow
                        .padding(.top, VeloraSpacing.s)
                }
                .padding(.bottom, VeloraSpacing.s)
                .background(OverlayScrollStyle())
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.text("Modes"))
        }
        .padding(.trailing, 10)
    }

    /// The dashed row that opens the template list. The whole row is the
    /// target: it fills under the pointer, and stays filled while the list
    /// is open.
    private var newModeRow: some View {
        let shape = RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous)
        let lit = hoveringNewMode || showsTemplates
        return Button { showsTemplates = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                Text(L10n.text("New mode")).font(.system(size: 13))
            }
            .foregroundStyle(lit ? AnyShapeStyle(Color(nsColor: .labelColor)) : AnyShapeStyle(VeloraPanel.ink2))
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(shape.fill(lit ? VeloraPanel.selection : Color.clear))
            .overlay(
                shape.strokeBorder(
                    lit ? VeloraPanel.hairlineStrong : VeloraPanel.hairline,
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(shape)
            .animation(VeloraMotion.quick, value: lit)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("n", modifiers: .command)
        .help(L10n.text("Add a mode"))
        .veloraPopover(
            isPresented: $showsTemplates, label: L10n.text("New mode"), arrowEdge: .top,
            onHoverChange: { hoveringNewMode = $0 }
        ) {
            ModeTemplateList(
                onPick: { template in
                    showsTemplates = false
                    vm.create(from: template.mode, sample: template.sample)
                },
                onImport: {
                    showsTemplates = false
                    importRecipe()
                })
        }
    }

    /// The open row follows the draft, so a name or app typed in the canvas
    /// shows in the rail at once.
    private func shown(_ mode: Mode) -> Mode {
        guard mode.id == vm.selectedID, !vm.draft.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            return mode
        }
        var live = vm.draft
        live.isProtected = mode.isProtected
        return live
    }

    private func step(from id: String, by offset: Int) {
        guard let index = vm.modes.firstIndex(where: { $0.id == id }),
              vm.modes.indices.contains(index + offset) else { return }
        vm.requestSelect(vm.modes[index + offset].id)
    }

    private func importRecipe() {
        guard vm.flush() else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.text("Import Mode Recipe")
        panel.message = L10n.text("Open a recipe as a new mode. It has no apps or sites until you add them.")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        vm.importRecipe(from: url)
    }
}

private struct ModeRailRow: View {
    let mode: Mode
    let selected: Bool
    let isDefault: Bool
    /// The rail's sliding-wash namespace (`ModeRail`).
    let pillSpace: Namespace.ID
    let open: () -> Void
    let step: (Int) -> Void
    @State private var hovering = false

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.row, style: .continuous)
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                IconTile(symbol: mode.symbol, color: mode.tileColor, side: 26)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Text(mode.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        // The mode named Default needs no second "Default".
                        if isDefault, mode.name != "Default" {
                            Text(L10n.text("Default"))
                                .font(.system(size: 10))
                                .foregroundStyle(VeloraPanel.ink2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(VeloraPanel.selection))
                        }
                    }
                    Text(mode.countSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeloraPanel.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let label = mode.shortcut.flatMap(Hotkey.init(modeShortcut:))?.displayLabel {
                    Kbd(label, style: .ghost)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 42)
            .background {
                if selected {
                    Self.shape
                        .fill(VeloraPanel.accentSoft)
                        .matchedGeometryEffect(id: "mode-rail-selection", in: pillSpace)
                } else {
                    Self.shape.fill(hovering ? VeloraPanel.selection : Color.clear)
                }
            }
            .contentShape(Self.shape)
            .animation(VeloraMotion.quick, value: hovering)
        }
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
        .onKeyPress(.upArrow) { step(-1); return .handled }
        .onKeyPress(.downArrow) { step(1); return .handled }
        .accessibilityLabel(mode.name)
        .accessibilityValue(mode.countSummary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What `+ New mode` opens: the six templates, then Import.
struct ModeTemplateList: View {
    let onPick: (ModeTemplate) -> Void
    let onImport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.text("Start from"))
                .font(.system(size: 11))
                .foregroundStyle(VeloraPanel.ink3)
                .padding(.horizontal, VeloraSpacing.m)
                .padding(.top, VeloraSpacing.m)
                .padding(.bottom, VeloraSpacing.xs)
            ForEach(ModeTemplate.all) { template in
                row(symbol: template.symbol, color: template.mode.tileColor,
                    title: template.title, summary: template.summary) {
                    onPick(template)
                }
            }
            Divider().padding(.vertical, VeloraSpacing.xs)
            row(symbol: "square.and.arrow.down", color: VeloraPanel.ink3,
                title: "Import…", summary: "Open a recipe file.", action: onImport)
                .padding(.bottom, VeloraSpacing.xs)
        }
        .frame(width: 300)
        .tint(VeloraBrand.accent)
    }

    private func row(
        symbol: String, color: Color, title: String, summary: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: VeloraSpacing.m) {
                IconTile(symbol: symbol, color: color, side: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.text(title)).font(.system(size: 13))
                    Text(L10n.text(summary)).font(.system(size: 11.5)).foregroundStyle(VeloraPanel.ink2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, VeloraSpacing.m)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Canvas

/// The open mode: a pinned header, then its cards in one scroller.
struct ModeCanvas: View {
    @ObservedObject var vm: ModesViewModel
    @State private var confirmsDelete = false
    @State private var confirmsReset = false

    var body: some View {
        Group {
            if vm.hasSelection {
                VStack(alignment: .leading, spacing: 0) {
                    ModeHeader(
                        vm: vm, export: exportRecipe,
                        askDelete: { confirmsDelete = true }, askReset: { confirmsReset = true })
                    if let error = vm.saveError {
                        Label(error, systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(VeloraStatus.warningText)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, VeloraSpacing.s)
                            .accessibilityLabel(L10n.format("Not saved: %@", error))
                    }
                    ScrollView {
                        ModeCards(vm: vm)
                            .padding(.bottom, VeloraSpacing.xl)
                            .background(OverlayScrollStyle())
                    }
                }
            } else {
                Text(L10n.text("No modes yet. Choose New mode to make one."))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert(L10n.format("Delete “%@”?", vm.selectedName ?? vm.draft.name), isPresented: $confirmsDelete) {
            Button(L10n.text("Delete"), role: .destructive) { vm.delete() }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("This removes the mode and its app and site rules."))
        }
        .alert(L10n.format("Reset “%@” to its default?", vm.selectedName ?? vm.draft.name), isPresented: $confirmsReset) {
            Button(L10n.text("Reset"), role: .destructive) { vm.resetToDefault() }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            // Apps another mode took since stay there: "Cursor stays in Work."
            Text((["Its cleanup, instructions, apps, sites and shortcut go back to Velora's defaults."]
                  + vm.resetNotes).joined(separator: " "))
        }
    }

    private func exportRecipe() {
        guard vm.flush() else { return }
        let panel = NSSavePanel()
        panel.title = L10n.text("Export Mode Recipe")
        panel.message = L10n.text("Shares the instructions and style. Apps, sites and the shortcut stay on this Mac.")
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(ModesViewModel.slug(vm.draft.name))-recipe.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        vm.exportRecipe(to: url)
    }
}

/// The cards, top to bottom. Its own view so the layout test can host it.
struct ModeCards: View {
    @ObservedObject var vm: ModesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: ModesMetrics.cardGap) {
            ModeTopRow {
                ModeStyleCard(vm: vm)
                ModeShortcutCard(vm: vm)
                ModeContextCard(vm: vm)
            }
            ModeInstructionsCard(vm: vm)
            ModeRulesCard(vm: vm)
            ModeExamplesCard(vm: vm)
            vocabularyLine
            ModeTestCard(vm: vm)
        }
    }

    /// Words and replacements left this pane for the Dictionary; the mode's
    /// own are still applied and kept in its file.
    @ViewBuilder private var vocabularyLine: some View {
        let words = vm.draft.vocabulary.count
        let replacements = vm.draft.replacements.count
        if words + replacements > 0 {
            SettingsFooter(L10n.format(
                "%@ apply only in this mode",
                [words > 0 ? (words == 1 ? "1 word" : "\(words) words") : nil,
                 replacements > 0 ? (replacements == 1 ? "1 replacement" : "\(replacements) replacements") : nil]
                    .compactMap { $0 }.joined(separator: " and ")))
                .padding(.horizontal, ModesMetrics.rowInset)
        }
    }
}

// MARK: - Header

/// Tile, name (edited in place), the BUILT-IN and kind tags, the "Saved"
/// mark and the ··· menu.
private struct ModeHeader: View {
    @ObservedObject var vm: ModesViewModel
    let export: () -> Void
    let askDelete: () -> Void
    let askReset: () -> Void
    @FocusState private var nameFocused: Bool
    @State private var hoveringName = false

    private var nameFont: Font { VeloraFont.serif(24) }

    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: vm.draft.symbol, color: vm.draft.tileColor, side: 34)

            if vm.resetsToDefault {
                // A mode Velora ships keeps its name; Duplicate makes your own.
                Text(vm.draft.name)
                    .font(nameFont)
                    .tracking(-0.25)
                    .lineLimit(1)
            } else {
                // A hidden Text of the same name sizes the field to its text,
                // so the tags hug it and a long name truncates before they
                // are pushed.
                Text(vm.draft.name.isEmpty ? L10n.text("Name") : vm.draft.name)
                    .font(nameFont)
                    .tracking(-0.25)
                    .lineLimit(1)
                    .opacity(0)
                    .accessibilityHidden(true)
                    .overlay(alignment: .leading) {
                        TextField(L10n.text("Name"), text: $vm.draft.name)
                            .textFieldStyle(.plain)
                            .font(nameFont)
                            .tracking(-0.25)
                            .focused($nameFocused)
                            // Return or leaving the field commits the name.
                            .onSubmit { vm.flush() }
                            .onChange(of: nameFocused) { _, focused in
                                if !focused { vm.flush() }
                            }
                            .accessibilityLabel(L10n.text("Mode name"))
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: VeloraRadius.control, style: .continuous)
                            .fill(nameFocused ? VeloraPanel.raised : hoveringName ? VeloraPanel.selection : Color.clear))
                    .veloraFocusRing(nameFocused, radius: VeloraRadius.control)
                    .onHover { hoveringName = $0 }
                    .padding(.leading, -4)
            }

            if vm.resetsToDefault { VeloraTag(L10n.text("Built-in")) }
            VeloraTag(L10n.text(vm.draft.tagLabel), tone: .warm)

            Spacer(minLength: VeloraSpacing.s)

            ModeSavedMark(saved: vm.justSaved)

            HeaderMenu(actions: L10n.text("Mode actions")) {
                ActionMenuItem(L10n.text("Duplicate")) { if vm.flush() { vm.duplicate() } }
                ActionMenuItem(L10n.text("Export…"), action: export)
                ActionMenuItem(L10n.text("Revert"), enabled: vm.canRevert) { vm.revert() }
                ActionMenuItem.divider
                if vm.resetsToDefault {
                    ActionMenuItem(
                        L10n.text("Reset to default…"), enabled: vm.canReset, destructive: true,
                        action: askReset)
                } else {
                    ActionMenuItem(
                        L10n.text("Delete…"), enabled: vm.canDelete, destructive: true,
                        action: askDelete)
                }
                ActionMenuItem.divider
                ActionMenuItem(L10n.text("Set as default"), enabled: !vm.isDefaultMode) { vm.setAsDefault() }
            }
        }
        .frame(height: WindowShellMetrics.titleHeight)
        .padding(.bottom, VeloraSpacing.m)
    }
}

/// "✓ Saved" beside the mode's header: on each autosave the check pops
/// in green and the word rises into place, then the mark settles back and
/// fades. Reduced motion keeps the fade alone.
private struct ModeSavedMark: View {
    let saved: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(VeloraStatus.success)
                .symbolEffect(.bounce, value: saved && !reduceMotion)
            Text(L10n.text("Saved"))
                .font(.system(size: 11))
                .foregroundStyle(VeloraPanel.ink3)
        }
        .lineLimit(1)
        .fixedSize()
        .opacity(saved ? 1 : 0)
        .offset(y: saved || reduceMotion ? 0 : 3)
        .blur(radius: saved || reduceMotion ? 0 : 2)
        .animation(saved ? VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion) ?? VeloraMotion.quick
                         : VeloraMotion.standard, value: saved)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("Saved"))
        .accessibilityHidden(!saved)
    }
}
