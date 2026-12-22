import SwiftUI

/// Advanced: one collapsed disclosure. Everything a person needs weekly lives
/// on the page above it; this holds what a power user reaches for now and
/// then: Action Mode power options, local agent access, the settings file
/// and diagnostics.
struct AdvancedSettingsView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    @ObservedObject var model: SettingsModel
    @Binding var expanded: Bool
    let openSetupAssistant: () -> Void

    @State private var musicPermission: NativeMediaPermission?
    @State private var requestingMusicPermission = false

    var body: some View {
        GroupCard {
            VStack(alignment: .leading, spacing: 0) {
                GroupRow(
                    label: L10n.text("Advanced"),
                    sub: L10n.text("Agent access, Action Mode, import and export, diagnostics.")
                ) {
                    Button(L10n.text(expanded ? "Hide" : "Show")) {
                        withAnimation(VeloraMotion.quick) { expanded.toggle() }
                    }
                    .buttonStyle(.capsule)
                    .accessibilityValue(expanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
                }
                if expanded {
                    actionModeRows
                    agentAccessRows
                    settingsFileRows
                    diagnosticsRows
                }
            }
        }
        .onAppear {
            model.refreshAgentIntegration()
            refreshMusicPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMusicPermission()
        }
    }

    /// A hairline, then a small capital label and the section's rows, inside
    /// the Advanced card.
    private func section<Rows: View>(
        _ title: String, @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupDivider()
            CardHeaderLabel(title)
                .padding(.horizontal, VeloraSpacing.cardInset)
                .padding(.top, 18)
                .padding(.bottom, 6)
            rows()
        }
    }

    // MARK: Action Mode

    private var actionModeRows: some View {
        section(L10n.text("Action Mode")) {
            Group {
                if CuaDriver.isInstalled {
                    SettingsToggleRow(
                        title: "Work in the background",
                        subtitle: "Velora works in the target app\u{2019}s window while yours stays in front.",
                        isOn: $model.backgroundActions)
                    GroupDivider()
                }
                SettingsToggleRow(
                    title: "Shell & coding agent access",
                    subtitle: "Run safe /bin/zsh commands and control local coding agents.",
                    isOn: $model.actionShellAccess)
                GroupDivider()
                GroupRow(
                    label: L10n.text("Action planner"),
                    sub: L10n.text("On-device by default. A CLI planner uses your installed tool.")
                ) {
                    CapsuleOptionMenu(
                        L10n.text("Action planner"),
                        value: Self.actionBrainTitle(for: model.actionBrainBackend),
                        selection: $model.actionBrainBackend,
                        items: [
                            CapsuleMenuItem("local", title: L10n.text("On-device MLX (Default)")),
                            CapsuleMenuItem("claude", title: "Claude CLI"),
                            CapsuleMenuItem("codex", title: "Codex CLI"),
                            CapsuleMenuItem("pi", title: "Pi CLI"),
                        ])
                }
                musicPermissionRow
            }
            .disabled(!model.actionsEnabled)
            .opacity(model.actionsEnabled ? 1 : 0.5)
        }
    }

    private static func actionBrainTitle(for backend: String) -> String {
        switch backend.lowercased() {
        case "claude": return "Claude CLI"
        case "codex": return "Codex CLI"
        case "pi": return "Pi CLI"
        default: return L10n.text("On-device MLX (Default)")
        }
    }

    /// Only while the user can act on it: a permanently "Allowed" row is dead weight.
    @ViewBuilder private var musicPermissionRow: some View {
        let actionable: [NativeMediaPermission?] = [.needsConsent, .denied, .unavailable]
        if actionable.contains(musicPermission) {
            GroupDivider()
            GroupRow(
                label: L10n.text("Music control"),
                sub: L10n.text("Allow once to play or pause Music without bringing it forward.")
            ) {
                switch musicPermission {
                case .needsConsent:
                    Button(requestingMusicPermission ? "Waiting\u{2026}" : "Allow\u{2026}",
                           action: requestMusicPermission)
                        .buttonStyle(.capsule)
                        .disabled(requestingMusicPermission)
                case .denied:
                    Button(L10n.text("Open Settings")) { Permissions.openAutomationSettings() }
                        .buttonStyle(.capsule)
                default:
                    Text(L10n.text("Open Music, then return here"))
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraPanel.ink2)
                }
            }
        }
    }

    private func refreshMusicPermission() {
        NativeMediaAutomation.shared.readMusicPermission { musicPermission = $0 }
    }

    private func requestMusicPermission() {
        requestingMusicPermission = true
        NativeMediaAutomation.shared.requestMusicPermission { permission in
            musicPermission = permission
            requestingMusicPermission = false
        }
    }

    // MARK: Agent access

    private var agentAccessRows: some View {
        section(L10n.text("Agent access")) {
            SettingsToggleRow(
                title: "Allow local CLI and agents",
                subtitle: "An owner-only control socket for scripts and agents. No network port.",
                isOn: $model.localAgentAccess)
            GroupDivider()
            AgentCapabilitySettingsView(enabled: model.localAgentAccess)
            if model.localAgentAccess {
                GroupDivider()
                agentIntegrationRow(
                    title: "Command-line tool",
                    detail: model.cliInstallPath ?? "Puts a \u{201C}velora\u{201D} command on your PATH.",
                    buttonTitle: model.cliInstallPath == nil ? "Install" : "Reinstall"
                ) { model.installCLITool() }
                GroupDivider()
                agentIntegrationRow(
                    title: "Agent skill",
                    detail: model.agentSkillInstalled
                        ? "Installed. Claude Code knows what it can ask Velora."
                        : "Teaches local agents where to look and what they can ask.",
                    buttonTitle: model.agentSkillInstalled ? "Reinstall" : "Install"
                ) { model.installAgentSkill() }
                if let error = model.agentIntegrationError {
                    GroupDivider()
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(VeloraStatus.warningText)
                        .padding(.horizontal, VeloraSpacing.cardInset)
                        .padding(.vertical, VeloraSpacing.s)
                }
            }
        }
    }

    /// Title and status on the left, the install action on the right.
    private func agentIntegrationRow(
        title: String, detail: String, buttonTitle: String, action: @escaping () -> Void
    ) -> some View {
        GroupRow(label: L10n.text(title), sub: L10n.text(detail)) {
            Button(L10n.text(buttonTitle), action: action)
                .buttonStyle(.capsule)
        }
    }

    // MARK: Settings file

    private var settingsFileRows: some View {
        section(L10n.text("Settings file")) {
            VStack(alignment: .leading, spacing: 4) {
                GroupRow(
                    label: L10n.text("Export or import"),
                    sub: L10n.text("Preferences, shortcuts and speech model. History and permissions stay here.")
                ) {
                    HStack(spacing: VeloraSpacing.xs) {
                        Button(L10n.text("Export\u{2026}")) { model.exportSettings() }
                            .buttonStyle(.capsule)
                        Button(L10n.text("Import\u{2026}")) { model.importSettings() }
                            .buttonStyle(.capsule)
                    }
                }
                if let result = model.settingsTransferResult {
                    Group {
                        if result.hasPrefix("Import failed") || result.hasPrefix("Export failed") {
                            Label(result, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(VeloraStatus.warningText)
                        } else {
                            Label(result, systemImage: "checkmark.circle.fill")
                                .foregroundStyle(VeloraPanel.ink2)
                        }
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, VeloraSpacing.cardInset)
                    .padding(.bottom, VeloraSpacing.s)
                }
            }
        }
    }

    // MARK: Diagnostics

    private var diagnosticsRows: some View {
        section(L10n.text("Diagnostics and setup")) {
            GroupRow(
                label: L10n.text("Data folder"),
                sub: L10n.text("Logs and settings, in Finder.")
            ) {
                Button(L10n.text("Open data folder")) { Self.revealDataFolder() }
                    .buttonStyle(.capsule)
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Diagnostics"),
                sub: L10n.text("Event types and times only. No words, recordings or app names.")
            ) {
                ExportDiagnosticsButton()
            }
            GroupDivider()
            GroupRow(
                label: L10n.text("Setup Assistant"),
                sub: L10n.text("Re-check permissions, microphone input, and model setup.")
            ) {
                Button(L10n.text("Run Setup Assistant\u{2026}"), action: openSetupAssistant)
                    .buttonStyle(.capsule)
            }
        }
    }

    /// The engine log selected in Finder, or the folder before one exists.
    private static func revealDataFolder() {
        let log = AppConfig.veloraDirectory.appendingPathComponent("engine.log")
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([AppConfig.veloraDirectory])
        }
    }
}
