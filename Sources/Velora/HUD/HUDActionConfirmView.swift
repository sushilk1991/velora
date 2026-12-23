import SwiftUI

/// "Send this in Slack?" with the exact text under it. Return says yes and
/// Esc says no; both are also buttons.
///
///     ╭───────────────────────────────────────────────╮
///     │ ✋ Send this in Slack?      Go ahead ⏎  Cancel esc │
///     │    “I'm late” · Priya                          │
///     ╰───────────────────────────────────────────────╯
///
/// Text that does not fit beside the buttons gets the full width below them:
/// nobody should have to say yes to words they cannot read.
struct HUDActionConfirmView: View {
    let title: String
    let detail: String
    let onAnswer: (Bool) -> Void

    static let detailLines = 10
    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let detailFont = NSFont.systemFont(ofSize: 11.5)
    private static let detailLineHeight = NSLayoutManager().defaultLineHeight(for: detailFont)
    private static let iconWidth: CGFloat = 16
    private static let headerHeight: CGFloat = 18

    var body: some View {
        let size = Self.size(title: title, detail: detail)
        Group {
            if Self.isCard(title: title, detail: detail) {
                VStack(alignment: .leading, spacing: VeloraSpacing.xs) {
                    HStack(spacing: VeloraSpacing.s) {
                        hand
                        heading
                        Spacer(minLength: VeloraSpacing.s)
                        answers
                    }
                    .frame(height: Self.headerHeight)
                    words.lineLimit(Self.detailLines).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, HUDGeometry.contentInsetV)
            } else {
                HStack(spacing: VeloraSpacing.s) {
                    hand
                    VStack(alignment: .leading, spacing: 1) {
                        heading
                        if !detail.isEmpty { words.lineLimit(1) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    answers
                }
            }
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .frame(width: size.width, height: size.height)
    }

    private var hand: some View {
        Image(systemName: "hand.raised.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(VeloraStatus.warning)
            .frame(width: Self.iconWidth)
            .accessibilityHidden(true)
    }

    private var heading: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.96))
            .lineLimit(1)
    }

    private var words: some View {
        Text(detail)
            .font(.system(size: 11.5))
            .foregroundStyle(Color.white.opacity(0.8))
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var answers: some View {
        HStack(spacing: VeloraSpacing.s) {
            answer(L10n.text("Go ahead"), key: "⏎", prominent: true) { onAnswer(true) }
            answer(L10n.text("Cancel"), key: "esc", prominent: false) { onAnswer(false) }
        }
        .fixedSize()
    }

    private func answer(
        _ title: String, key: String, prominent: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(prominent ? VeloraBrand.skyLink.color : Color.white.opacity(0.8))
                Text(key)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .hudKeycap(radius: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    // MARK: Size

    private static func pillWidth(title: String, detail: String) -> CGFloat {
        let small = NSFont.systemFont(ofSize: 11, weight: .semibold)
        // 80: two keycaps and the gaps around them.
        let answers = HUDGeometry.textWidth(L10n.text("Go ahead"), font: small)
            + HUDGeometry.textWidth(L10n.text("Cancel"), font: small) + 80
        let text = max(HUDGeometry.textWidth(title, font: titleFont),
                       HUDGeometry.textWidth(detail, font: detailFont))
        return HUDGeometry.contentInsetH * 2 + iconWidth + VeloraSpacing.s * 2 + text + answers
    }

    private static func isCard(title: String, detail: String) -> Bool {
        pillWidth(title: title, detail: detail) > HUDGeometry.maxListeningWidth
    }

    static func size(title: String, detail: String) -> CGSize {
        guard isCard(title: title, detail: detail) else {
            return CGSize(width: max(pillWidth(title: title, detail: detail), 300), height: HUDGeometry.height)
        }
        let lines = min(max(Self.lines(detail), 1), CGFloat(detailLines))
        let height = HUDGeometry.contentInsetV * 2 + headerHeight + VeloraSpacing.xs + ceil(lines * detailLineHeight)
        return CGSize(width: HUDGeometry.maxListeningWidth, height: max(height, HUDGeometry.height))
    }

    /// Lines the text needs across the card.
    static func lines(_ detail: String) -> CGFloat {
        ((detail as NSString).boundingRect(
            with: NSSize(width: HUDGeometry.maxListeningWidth - HUDGeometry.contentInsetH * 2,
                         height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: detailFont])
            .height / detailLineHeight).rounded()
    }
}
