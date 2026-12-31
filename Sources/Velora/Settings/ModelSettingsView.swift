import SwiftUI

/// Which language Velora listens for, as one menu. The old three controls
/// (language, "English only" scope, per-keyboard rules) were one decision.
enum DictationLanguageChoice {
    struct Item: Hashable {
        /// "auto" or an ISO code.
        let language: String
        /// English-only speech models (the `english` language scope).
        let englishOnly: Bool
    }

    static let languages: [(code: String, title: String)] = [
        ("auto", "Auto-detect"), ("hi", "Hindi"),
        ("es", "Spanish"), ("zh", "Mandarin Chinese"), ("ar", "Arabic"),
        ("fr", "French"), ("pt", "Portuguese"), ("de", "German"),
        ("it", "Italian"), ("ja", "Japanese"),
    ]

    /// What the menu shows for the saved language and scope.
    static func current(language: String, scope: String) -> Item {
        scope == "english" ? Item(language: "en", englishOnly: true)
            : Item(language: language, englishOnly: false)
    }

    static func title(_ item: Item) -> String {
        if item.englishOnly { return L10n.text("English only") }
        if item.language == "en" { return L10n.text("English") }
        let match = languages.first { $0.code == item.language }?.title ?? item.language
        return L10n.text(match)
    }

    static func menuItems(current: Item) -> [CapsuleMenuItem<Item>] {
        var items = [CapsuleMenuItem(Item(language: "auto", englishOnly: false), title: title(Item(language: "auto", englishOnly: false)))]
        items.append(CapsuleMenuItem(Item(language: "en", englishOnly: true), title: L10n.text("English only")))
        // English on the multilingual models stays reachable for anyone who has it saved.
        if current == Item(language: "en", englishOnly: false) {
            items.append(CapsuleMenuItem(current, title: title(current)))
        }
        for entry in languages where entry.code != "auto" {
            let item = Item(language: entry.code, englishOnly: false)
            items.append(CapsuleMenuItem(item, title: title(item)))
        }
        if !items.contains(where: { $0.value == current }) {
            items.append(CapsuleMenuItem(current, title: title(current)))
        }
        return items
    }

    static func apply(_ item: Item, to model: SettingsModel) {
        let scope = item.englishOnly ? "english" : "multilingual"
        if model.languageScope != scope { model.languageScope = scope }
        if model.language != item.language { model.language = item.language }
    }
}

/// Language & models: the dictation language, the speech model, and Smart
/// Writing with its backend. Speech and writing models download once and run
/// locally on this Mac; progress and failures show inline in each row.
struct ModelSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @StateObject private var backend: WritingBackendModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storageUsed: String = ModelSettingsView.calculating
    @State private var cachedModels: [ModelStorage.CachedModel] = []
    @State private var removalCandidate: String?
    @State private var speechExpanded: Bool
    /// Snapshot fixtures only: stands in for the disk scan so offscreen
    /// renders can show the "Downloaded" state. Production leaves it nil.
    var previewCachedModels: [ModelStorage.CachedModel]?

    init(
        model: SettingsModel,
        backend: WritingBackendModel = WritingBackendModel(),
        previewCachedModels: [ModelStorage.CachedModel]? = nil,
        speechExpanded: Bool = false
    ) {
        self.model = model
        _backend = StateObject(wrappedValue: backend)
        self.previewCachedModels = previewCachedModels
        _speechExpanded = State(initialValue: speechExpanded)
    }

    /// Shown in the storage header until the first disk scan finishes.
    private static let calculating = "Calculating…"

    private struct Choice: Identifiable {
        let id: String
        let name: String
        let detail: String
        let size: String
        let isRecommended: Bool
    }

    /// The disk scan, or the snapshot fixture standing in for it.
    private var knownCachedModels: [ModelStorage.CachedModel] { previewCachedModels ?? cachedModels }

    private var storageCaption: String {
        guard let previewCachedModels else { return storageUsed }
        return Self.sizeLabel(previewCachedModels, empty: "No models downloaded")
    }

    private var cachedByID: [String: ModelStorage.CachedModel] {
        Dictionary(uniqueKeysWithValues: knownCachedModels.map { ($0.id, $0) })
    }

    private var speechChoices: [Choice] {
        let engine = model.sttEngineModels
        let recommended = model.speechRecommendation
        let base: [Choice]
        if !engine.isEmpty {
            base = engine.map {
                Choice(
                    id: $0.id, name: $0.displayName,
                    detail: $0.description, size: $0.size,
                    isRecommended: $0.id == recommended)
            }
        } else {
            base = STTModel.all.map {
                Choice(
                    id: $0.id, name: $0.displayName,
                    detail: $0.languages, size: $0.size,
                    isRecommended: $0.id == recommended)
            }
        }
        return sortChoices(base, selected: model.sttModel)
    }

    /// The three Smart Writing answers in onboarding's order, LFM3 Fast
    /// first. Max Accuracy names the 4B precision this Mac's memory gets.
    /// Copy comes from the app catalog so it matches onboarding; sizes come
    /// from the engine registry once it has reported.
    private var smartWritingRows: [(answer: SmartWritingChoice, choice: Choice)] {
        let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return SmartWritingChoice.allCases.map { answer in
            guard let id = answer.cleanupModelID(ramGB: ramGB) else {
                return (answer, Choice(
                    id: Self.smartWritingOffID, name: L10n.text("Off (Speech Only)"),
                    detail: L10n.text("Types exactly what you said, instantly. Voice Edit and Action Mode need Smart Writing."),
                    size: "", isRecommended: false))
            }
            let catalog = CleanupModel.catalog(id)
            let advertised = model.cleanupEngineModels.first { $0.id == id }
            return (answer, Choice(
                id: id,
                name: L10n.text(catalog?.displayName ?? advertised?.displayName ?? id),
                detail: L10n.text(catalog?.detail ?? advertised?.description ?? ""),
                size: advertised?.size ?? catalog?.size ?? "",
                isRecommended: answer == .fast))
        }
    }

    private static let smartWritingOffID = "smart-writing-off"

    private func sortChoices(_ choices: [Choice], selected: String) -> [Choice] {
        choices.sorted { lhs, rhs in
            if (lhs.id == selected) != (rhs.id == selected) {
                return lhs.id == selected
            }
            if lhs.isRecommended != rhs.isRecommended {
                return lhs.isRecommended
            }
            // Single-language packs are tiny, but they are the specialist
            // choice: keep them below the models that suit anyone.
            let leftSpecialist = lhs.id.hasPrefix(STTModel.tinyASRPrefix)
            if leftSpecialist != rhs.id.hasPrefix(STTModel.tinyASRPrefix) { return !leftSpecialist }
            let leftBytes = ModelChoiceOrder.downloadBytes(lhs.size)
            let rightBytes = ModelChoiceOrder.downloadBytes(rhs.size)
            if leftBytes != rightBytes { return leftBytes < rightBytes }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Selected choices and in-flight models remain protected from deletion.
    private var activeModelIDs: Set<String> {
        Set([model.sttModel, model.cleanupModel].filter { !$0.isEmpty })
            .union(model.downloads.protectedModels)
    }

    /// Failures the rows cannot resolve on their own. Progress lives inline
    /// in each row, so the banner appears only when something needs a hand.
    private var downloadAlerts: [ModelDownload] {
        model.downloads.downloads.filter { item in
            model.downloads.isUserVisibleFailure(item)
                && model.downloads.abandoned[item.kind] != item.model
        }
    }

    private var hasDownloadAlert: Bool {
        !downloadAlerts.isEmpty
            || !model.downloads.selectionErrors.isEmpty
            || model.storageError != nil
    }

    /// The writing model serving now, counting the LFM3 default before the
    /// engine names one.
    private var activeWritingID: String {
        let id = model.activeWritingModelID
        if id.isEmpty, model.cleanupEnabled, model.smartWritingChoice == .fast {
            return CleanupModel.recommendedFastID
        }
        return id
    }

    private func rowPhase(_ id: String, kind: DownloadKind) -> ModelRowPhase {
        let active = kind == .stt ? model.sttModel : activeWritingID
        let phase = model.downloads.rowPhase(
            model: id, kind: kind, active: active, cached: cachedByID[id] != nil)
        // Turning Smart Writing back on reloads the saved model: it is the
        // pick in flight even though it already names the serving one.
        if kind == .cleanup, phase == .active, model.downloads.pending[.cleanup] == id,
           !model.cleanupLoaded {
            return .loading
        }
        return phase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPageContent.sectionGap) {
            if hasDownloadAlert {
                downloadBannerCard
            }
            speechCard
            writingCard
        }
        .task(id: model.storageRevision) { await refreshStorage() }
        .onAppear { model.requestStatus() }
        .onChange(of: model.downloads.pending[.stt] != nil) { _, switching in
            if switching { speechExpanded = true }
        }
        .alert("Remove Velora model copies?", isPresented: Binding(
            get: { removalCandidate != nil },
            set: { if !$0 { removalCandidate = nil } })) {
                Button(L10n.text("Cancel"), role: .cancel) { removalCandidate = nil }
                Button(L10n.text("Remove"), role: .destructive) {
                    if let id = removalCandidate { model.removeModelCopies(id) }
                    removalCandidate = nil
                }
            } message: {
                Text(L10n.text("Only inactive copies managed by Velora are removed. Shared Hub files and imported models stay on your Mac. You can download the model again later."))
            }
    }

    // MARK: Language and speech model

    private var languageBinding: Binding<DictationLanguageChoice.Item> {
        Binding(
            get: { DictationLanguageChoice.current(language: model.language, scope: model.languageScope) },
            set: { DictationLanguageChoice.apply($0, to: model) })
    }

    private var speechCard: some View {
        let current = languageBinding.wrappedValue
        let active = speechChoices.first { $0.id == model.sttModel }
        let summary = [active?.name ?? shortName(model.sttModel), active?.size]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
        return GroupCard(
            header: L10n.text("Language & models"),
            headerCaption: storageCaption == Self.calculating ? nil : storageCaption
        ) {
            GroupRow(
                label: L10n.text("Language"),
                sub: L10n.text("Auto-detect follows you between languages.")
            ) {
                CapsuleOptionMenu(
                    L10n.text("Language"),
                    value: DictationLanguageChoice.title(current),
                    selection: languageBinding,
                    items: DictationLanguageChoice.menuItems(current: current))
            }
            GroupDivider()
            Button {
                withAnimation(reduceMotion ? nil : VeloraMotion.quick) { speechExpanded.toggle() }
            } label: {
                GroupRow(label: L10n.text("Speech model"), sub: summary) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(speechExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(speechExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
            if speechExpanded {
                ForEach(speechChoices) { choice in
                    GroupDivider()
                    modelCatalogRow(
                        choice: choice,
                        kind: .stt,
                        phase: rowPhase(choice.id, kind: .stt),
                        disabled: !model.downloads.isCurrent && !model.sttEngineModels.isEmpty
                    ) {
                        model.setSpeechModel(choice.id)
                    }
                }
            }
        }
    }

    // MARK: Smart Writing

    private var writingCard: some View {
        let writingDisabled = !model.downloads.isCurrent
        return WritingBackendView(
            backend: backend,
            localStateCaption: L10n.text(!model.cleanupEnabled ? "Off" : model.cleanupLoaded ? "Loaded" : "Standby")
        ) {
            ForEach(smartWritingRows, id: \.choice.id) { row in
                GroupDivider()
                modelCatalogRow(
                    choice: row.choice,
                    kind: .cleanup,
                    // Fast also covers the default before the engine names a
                    // model.
                    phase: row.answer == .off
                        ? (!model.cleanupEnabled && model.downloads.pending[.cleanup] == nil
                           ? .active : .idle)
                        : rowPhase(row.choice.id, kind: .cleanup),
                    disabled: row.answer != .off && writingDisabled
                ) {
                    model.selectSmartWriting(row.answer)
                }
            }
            if !model.cleanupEnabled {
                GroupDivider()
                SettingsToggleRow(
                    title: "Remove um and uh",
                    subtitle: "Cleans hesitations without rewriting. As Heard and technical modes keep their words.",
                    isOn: $model.removeHesitations)
            }
        }
    }

    // MARK: Needs attention

    private var downloadBannerCard: some View {
        GroupCard(header: L10n.text("Needs attention")) {
            VStack(alignment: .leading, spacing: VeloraSpacing.s) {
                ForEach(downloadAlerts) { item in
                    downloadAlertRow(item)
                }
                ForEach([DownloadKind.stt, .cleanup], id: \.rawValue) { kind in
                    if let error = model.downloads.selectionErrors[kind],
                       !downloadAlerts.contains(where: { $0.kind == kind }) {
                        alertLine(error)
                    }
                }
                if let error = model.storageError {
                    alertLine(error)
                }
            }
            .padding(.horizontal, VeloraSpacing.cardInset)
            .padding(.vertical, VeloraSpacing.m)
        }
    }

    private func alertLine(_ text: String) -> some View {
        Label {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(VeloraStatus.warning)
        }
    }

    private func downloadAlertRow(_ item: ModelDownload) -> some View {
        HStack(alignment: .center, spacing: VeloraSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                alertLine(L10n.format(
                    item.state == .retry_wait ? "%@ paused, retrying shortly" : "%@ couldn’t finish",
                    displayName(item.model, kind: item.kind)))
                if let message = item.error?.message {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 22)
                }
            }
            Spacer(minLength: VeloraSpacing.s)
            if item.retryAllowed {
                Button(L10n.text("Retry")) { model.downloads.request(item, .retry) }
                    .buttonStyle(.capsule)
                    .disabled(!model.downloads.canAct(item, .retry))
            }
        }
    }

    private func displayName(_ id: String, kind: DownloadKind) -> String {
        if kind == .stt {
            if let engine = model.sttEngineModels.first(where: { $0.id == id }) { return engine.displayName }
            if let catalog = STTModel.all.first(where: { $0.id == id }) { return catalog.displayName }
        } else {
            if let catalog = CleanupModel.catalog(id) { return catalog.displayName }
            if let engine = model.cleanupEngineModels.first(where: { $0.id == id }) { return engine.displayName }
        }
        return shortName(id)
    }

    // MARK: Model catalog row

    private func modelCatalogRow(
        choice: Choice,
        kind: DownloadKind,
        phase: ModelRowPhase,
        disabled: Bool,
        onSelect: @escaping () -> Void
    ) -> some View {
        let cached = cachedByID[choice.id]
        let canRemove = cached.map { ModelStorage.canRemove($0, protected: activeModelIDs) } ?? false
        let isChosen = phase.isChosen

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: VeloraSpacing.s) {
                // The chosen row never dims: a stale engine report only blocks
                // the tap (which would re-pick what is already picked).
                Button(action: { if !disabled { onSelect() } }) {
                    HStack(alignment: .top, spacing: VeloraSpacing.m) {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isChosen
                                             ? AnyShapeStyle(VeloraBrand.accent)
                                             : AnyShapeStyle(.tertiary))
                            .padding(.top, 1)
                            .contentTransition(.symbolEffect(.replace))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(choice.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if choice.isRecommended {
                                    VeloraBadge(L10n.text("Recommended"), tint: VeloraBrand.accent)
                                }
                                if phase == .downloaded {
                                    Text(L10n.text("Downloaded"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(VeloraPanel.ink3)
                                        .help(L10n.text("Already on this Mac. Switching is instant."))
                                }
                            }
                            if !choice.detail.isEmpty {
                                Text(choice.detail)
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeloraPanel.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: VeloraSpacing.s)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled && !isChosen)
                .accessibilityAddTraits(isChosen ? .isSelected : [])

                VStack(alignment: .trailing, spacing: 3) {
                    if !choice.size.isEmpty {
                        Text(choice.size)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(VeloraPanel.ink3)
                    }
                    if phase == .active {
                        activeBadge(untilReady: false)
                    } else if phase == .activeUntilReady {
                        activeBadge(untilReady: true)
                    }
                }

                if canRemove {
                    Button {
                        removalCandidate = choice.id
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.downloads.isCurrent)
                    .help(L10n.text("Remove downloaded copy"))
                    .accessibilityLabel(L10n.format("Remove %@", choice.name))
                }
            }
            if phase.isInFlight || isFailure(phase) {
                rowStatus(phase, kind: kind)
                    .padding(.leading, 26)  // under the name, past the 14 pt mark + 12 pt gap
                    .padding(.top, VeloraSpacing.s)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, VeloraSpacing.cardInset)
        .padding(.vertical, VeloraSpacing.m)
        .background(isChosen ? VeloraBrand.accent.opacity(0.07) : Color.clear)
        .animation(reduceMotion ? nil : VeloraMotion.quick, value: phase)
    }

    private func isFailure(_ phase: ModelRowPhase) -> Bool {
        if case .failed = phase { return true }
        return false
    }

    /// "Active" in accent; "Active until ready" quieter, on the row that
    /// keeps serving dictation while the new pick gets ready.
    private func activeBadge(untilReady: Bool) -> some View {
        Text(L10n.text(untilReady ? "Active until ready" : "Active"))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(untilReady ? AnyShapeStyle(VeloraPanel.ink3) : AnyShapeStyle(VeloraBrand.accent))
            .lineLimit(1)
            .fixedSize()
            .help(untilReady
                  ? L10n.text("Dictation keeps using this model until the new one is ready.")
                  : "")
    }

    /// The selected row's own story: what is happening, how far along, how
    /// long is left, and a way out.
    @ViewBuilder
    private func rowStatus(_ phase: ModelRowPhase, kind: DownloadKind) -> some View {
        let canCancel = model.canCancelPendingSelection(kind)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                switch phase {
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(VeloraStatus.warning)
                case .downloading:
                    EmptyView()
                default:
                    ProgressView().controlSize(.mini)
                }
                Text(Self.statusText(phase))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(isFailure(phase)
                                     ? AnyShapeStyle(VeloraStatus.warningText)
                                     : AnyShapeStyle(VeloraBrand.accent))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: VeloraSpacing.s)
                if canCancel && phase.isInFlight {
                    Button(L10n.text("Cancel")) { model.cancelPendingSelection(kind) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeloraBrand.link)
                        .help(L10n.text("Stop switching and keep the current model."))
                }
            }
            if case .downloading(let progress) = phase {
                HStack(spacing: VeloraSpacing.s) {
                    ThinProgressBar(fraction: progress.fraction)
                    Text(progress.bytes)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func statusText(_ phase: ModelRowPhase) -> String {
        let selected = L10n.text("Selected")
        switch phase {
        case .preparing:
            return "\(selected) · \(L10n.text("Preparing download…"))"
        case .downloading(let progress):
            return "\(selected) · \(L10n.text("Downloading")) \(progress.summary)"
        case .loading:
            return "\(selected) · \(L10n.text("Loading into memory…"))"
        case .retrying:
            return "\(selected) · \(L10n.text("Connection interrupted, retrying…"))"
        case .failed(let message):
            return message
        case .active: return L10n.text("Active")
        case .activeUntilReady: return L10n.text("Active until ready")
        case .downloaded: return L10n.text("Downloaded")
        case .idle: return ""
        }
    }

    // MARK: Storage

    private func shortName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    private func refreshStorage() async {
        let scanned: [ModelStorage.CachedModel]
        if let previewCachedModels {
            scanned = previewCachedModels
        } else {
            scanned = await ModelStorage.scan()
        }
        cachedModels = scanned
        storageUsed = Self.sizeLabel(scanned, empty: "No models downloaded")
    }

    private static func sizeLabel(_ models: [ModelStorage.CachedModel], empty: String) -> String {
        let total = models.reduce(Int64(0)) { $0 + $1.bytes }
        if total == 0 { return empty }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
}

/// A 4 pt progress track in the accent colour; a nil fraction draws the
/// empty track (bytes are flowing but the total is unknown).
struct ThinProgressBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                if let fraction {
                    Capsule()
                        .fill(VeloraBrand.accent)
                        .frame(width: max(4, proxy.size.width * min(max(fraction, 0), 1)))
                }
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded(.down)))%" } ?? "")
    }
}
