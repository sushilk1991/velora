import SwiftUI

/// The four grants a user can fix, one row each: what it is for, where it
/// stands, and the one button that moves it. Statuses are read again when the
/// app becomes active and when the card appears.
struct PermissionsCard: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    /// The live readings; a snapshot fixture passes its own.
    var readStatus: (PermissionKind) -> PermissionStatus = Permissions.status(of:)
    var isDevelopmentBuild = Permissions.isDevelopmentBuild

    @State private var statuses: [PermissionKind: PermissionStatus] = [:]
    /// A Grant the system could not show a second time sends the user to
    /// System Settings instead.
    @State private var asked: Set<PermissionKind> = []

    var body: some View {
        GroupCard(
            header: L10n.text("Permissions"),
            footer: isDevelopmentBuild
                ? "This is a development build. macOS ties these grants to the app that launched it, not to Velora, so build/Velora.app shows the real answer."
                : nil
        ) {
            ForEach(Array(PermissionKind.allCases.enumerated()), id: \.element) { index, kind in
                if index > 0 { GroupDivider() }
                row(kind)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        for kind in PermissionKind.allCases { statuses[kind] = readStatus(kind) }
    }

    private func row(_ kind: PermissionKind) -> some View {
        let status = statuses[kind] ?? .onUse
        return HStack(spacing: VeloraSpacing.m) {
            IconTile(symbol: Self.symbol(kind), color: Self.tint(kind), side: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(Self.title(kind))).font(.system(size: 13, weight: .medium))
                Text(L10n.text(Self.purpose(kind)))
                    .font(.system(size: 12))
                    .foregroundStyle(VeloraPanel.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: VeloraSpacing.s)
            PermissionPill(status: status)
            action(kind, status)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, VeloraSpacing.s)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func action(_ kind: PermissionKind, _ status: PermissionStatus) -> some View {
        switch Self.action(for: status, asked: asked.contains(kind)) {
        case .grant:
            Button(L10n.text("Grant")) {
                asked.insert(kind)
                Permissions.grant(kind) { refresh() }
            }
            .buttonStyle(.primaryCapsule)
        case .openSystemSettings:
            Button(L10n.text("Open System Settings")) { Permissions.openSettings(for: kind) }
                .buttonStyle(.capsule)
        case .none:
            EmptyView()
        }
    }

    enum Action: Equatable { case grant, openSystemSettings, none }

    /// Grant while the system can still prompt; System Settings once it
    /// cannot (refused, or already asked this session and still not granted).
    static func action(for status: PermissionStatus, asked: Bool) -> Action {
        switch status {
        case .granted: return .none
        case .needed: return asked ? .openSystemSettings : .grant
        case .denied, .onUse: return .openSystemSettings
        }
    }

    static func title(_ kind: PermissionKind) -> String {
        switch kind {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .systemAudio: return "System Audio"
        }
    }

    static func purpose(_ kind: PermissionKind) -> String {
        switch kind {
        case .microphone: return "Hears you when you dictate."
        case .accessibility: return "Types the result into other apps."
        case .inputMonitoring: return "Notices your shortcut in every app."
        case .systemAudio: return "Records the other side of meetings."
        }
    }

    /// One tile colour per permission, as the sidebar tiles do.
    static func tint(_ kind: PermissionKind) -> Color {
        let hex: UInt32
        switch kind {
        case .microphone: hex = 0xE5484D
        case .accessibility: hex = 0x0F74C5
        case .inputMonitoring: hex = 0x8E4EC6
        case .systemAudio: hex = 0x30A46C
        }
        return Color(
            .sRGB, red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    static func symbol(_ kind: PermissionKind) -> String {
        switch kind {
        case .microphone: return "mic.fill"
        case .accessibility: return "accessibility"
        case .inputMonitoring: return "keyboard.fill"
        case .systemAudio: return "speaker.wave.2.fill"
        }
    }
}

/// Status as a word and a symbol as well as a colour: the glyph in the
/// status colour, the word in its readable text shade, on a soft wash of
/// the colour with a hairline rim. A change of status morphs the glyph.
struct PermissionPill: View {
    let status: PermissionStatus

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
            Text(L10n.text(title))
                .foregroundStyle(textTint)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Capsule().fill(tint.opacity(0.13)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 0.5))
        .fixedSize()
        .animation(VeloraMotion.unlessReduced(VeloraMotion.spring, reduceMotion), value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text(title))
    }

    private var textTint: Color {
        switch status {
        case .granted: return VeloraStatus.successText
        case .needed: return VeloraStatus.warningText
        case .denied: return VeloraStatus.dangerText
        case .onUse: return .secondary
        }
    }

    private var title: String {
        switch status {
        case .granted: return "Granted"
        case .needed: return "Needed"
        case .denied: return "Denied"
        case .onUse: return "Asked when a meeting starts"
        }
    }

    private var symbol: String {
        switch status {
        case .granted: return "checkmark.circle.fill"
        case .needed: return "exclamationmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        case .onUse: return "clock.fill"
        }
    }

    private var tint: Color {
        switch status {
        case .granted: return VeloraStatus.success
        case .needed: return VeloraStatus.warning
        case .denied: return VeloraStatus.danger
        case .onUse: return .secondary
        }
    }
}
