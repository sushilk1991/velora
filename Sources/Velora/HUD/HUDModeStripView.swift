import SwiftUI

/// The row of modes beside the pill. While recording, Tab and the digits move
/// along it; after a dictation it reads "Retry in…". Clicking a mode picks it.
///
///   ╭──────────────────────────────────────────────────────────╮
///   │ ✓ Default 1   ✉ Email 2   ✎ Note 3   ✦ Agent 4   ‹› Code 5│
///   ╰──────────────────────────────────────────────────────────╯
struct HUDModeStripView: View {
    let strip: HUDModeStrip
    let onPick: (String) -> Void
    let onHover: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The selected chip's lit pill, matched across chips so Tab, a digit
    /// or an app switch slides it to the new mode.
    @Namespace private var pillSpace
    @State private var hoveredID: String?

    private var width: CGFloat { HUDGeometry.stripWidth(strip) }
    private var visible: Range<Int> { HUDGeometry.stripVisibleRange(strip) }
    private var pages: Bool { HUDGeometry.stripOverflows(strip) }

    var body: some View {
        HStack(spacing: 0) {
            // The title stays put; only the modes scroll.
            if let title = strip.title {
                Text(L10n.text(title))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, VeloraSpacing.m)
                    .padding(.trailing, VeloraSpacing.xs)
            }
            // A row that cannot hold every mode shows whole chips only, with
            // a chevron where more wait; Tab and the digits bring them in.
            HStack(spacing: 0) {
                if pages { hint("chevron.left", on: visible.lowerBound > 0) }
                HStack(spacing: HUDGeometry.stripItemGap) {
                    ForEach(strip.items[visible]) { item in
                        chip(item).id(item.id)
                    }
                }
                .fixedSize()
                .animation(VeloraMotion.unlessReduced(VeloraMotion.glide, reduceMotion), value: strip.selectedID)
                .animation(VeloraMotion.quick, value: hoveredID)
                .frame(maxWidth: .infinity)
                if pages { hint("chevron.right", on: visible.upperBound < strip.items.count) }
            }
            .padding(.horizontal, VeloraSpacing.s)
            .frame(maxHeight: .infinity)
        }
        .frame(width: width, height: HUDGeometry.stripHeight)
        .background(surface)
        .overlay(HUDGeometry.stripSurface.strokeBorder(HUDPalette.hairline, lineWidth: 1))
        .clipShape(HUDGeometry.stripSurface)
        .shadow(color: .black.opacity(0.40), radius: 14, x: 0, y: 6)
        .onHover(perform: onHover)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text(strip.title ?? "Modes"))
    }

    /// Reserves its width even when empty, so the chips do not shift as the
    /// selection moves along the row.
    private func hint(_ symbol: String, on: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Color.white.opacity(on ? 0.55 : 0))
            .frame(width: HUDGeometry.stripHintWidth)
            .accessibilityHidden(true)
    }

    private var surface: some View {
        ZStack {
            HUDGeometry.stripSurface.fill(.ultraThinMaterial)
            HUDGeometry.stripSurface
                .fill(HUDPalette.obsidian.opacity(reduceTransparency ? 0.97 : 0.90))
        }
    }

    private static var chipShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: HUDGeometry.stripHeight / 2 - 4, style: .continuous)
    }

    /// The active mode's pill: a white 14 % wash with a rim that catches
    /// light along its top edge, like the pill's own specular hairline.
    private var activePill: some View {
        Self.chipShape
            .fill(Color.white.opacity(0.14))
            .overlay(
                Self.chipShape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.03)],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.5))
            .matchedGeometryEffect(id: "strip-active-pill", in: pillSpace)
    }

    private func chip(_ item: HUDModeStrip.Item) -> some View {
        let selected = item.id == strip.selectedID
        let hovering = !selected && hoveredID == item.id
        return Button { onPick(item.id) } label: {
            HStack(spacing: VeloraSpacing.xs) {
                Image(systemName: selected ? "checkmark" : item.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected ? VeloraBrand.sky.color : Color.white.opacity(hovering ? 0.9 : 0.72))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: HUDGeometry.stripSymbolSide)
                Text(item.name)
                    .font(Font(HUDGeometry.stripFont))
                    .foregroundStyle(Color.white.opacity(selected || hovering ? 1 : 0.86))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: HUDGeometry.stripNameWidth(item), alignment: .leading)
                if let digit = item.digit {
                    // The active mode's key lights in sky, so the digit that
                    // would pick it again reads as "this one".
                    Text("\(digit)")
                        .font(Font(HUDGeometry.stripDigitFont))
                        .foregroundStyle(selected ? VeloraBrand.skyLink.color : Color.white.opacity(0.62))
                        .frame(width: 14, height: 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(selected ? VeloraBrand.sky.color.opacity(0.22) : Color.white.opacity(0.08)))
                }
            }
            .padding(.horizontal, HUDGeometry.stripChipInset)
            .frame(height: HUDGeometry.stripHeight - VeloraSpacing.s)
            .background {
                if selected {
                    activePill
                } else {
                    Self.chipShape.fill(Color.white.opacity(hovering ? 0.06 : 0))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable(scale: VeloraMotion.pressScale))
        .onHover { inside in
            if inside {
                hoveredID = item.id
            } else if hoveredID == item.id {
                hoveredID = nil
            }
        }
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

extension HUDGeometry {
    /// The strip's outline: rounded like the pill, a little squarer so a row
    /// of chips sits inside it.
    static var stripSurface: RoundedRectangle {
        RoundedRectangle(cornerRadius: stripHeight / 2, style: .circular)
    }
}

/// "Always use Agent in Rex?" — the pill that follows a second override of
/// the same mode in the same app. Reuses the learned toast's skin.
struct HUDRuleOfferView: View {
    let mode: String
    let appName: String
    let bundleID: String
    let width: CGFloat
    let onAnswer: (Bool) -> Void

    var body: some View {
        HStack(spacing: VeloraSpacing.s) {
            AppIconImage(bundleID: bundleID, size: HUDGeometry.chipIconSide)
                .clipShape(RoundedRectangle(
                    cornerRadius: HUDGeometry.chipIconCornerRadius, style: .continuous))
            Text(HUDRuleOfferView.question(mode: mode, appName: appName))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.96))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            answer(L10n.text("Yes"), prominent: true) { onAnswer(true) }
            answer(L10n.text("No"), prominent: false) { onAnswer(false) }
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: width)
    }

    static func question(mode: String, appName: String) -> String {
        String(format: L10n.text("Always use %@ in %@?"), mode, appName)
    }

    private func answer(
        _ title: String, prominent: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(
                    prominent ? VeloraBrand.skyLink.color : Color.white.opacity(0.76))
                .frame(width: HUDGeometry.ruleOfferButton.width,
                       height: HUDGeometry.ruleOfferButton.height)
                .contentShape(Capsule())
                .background(
                Capsule().fill(
                    prominent ? VeloraBrand.sky.color.opacity(0.18) : Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

extension HUDGeometry {
    /// One answer button of the offer pill. Fixed, so the hit rects below and
    /// the view cannot drift apart.
    static let ruleOfferButton = CGSize(width: 56, height: 26)

    /// The Yes and No buttons in capsule-local coordinates (origin top-left),
    /// trailing edge first-to-last: Yes, then No.
    static func ruleOfferAnswerRects(capsule: CGSize) -> (yes: CGRect, no: CGRect) {
        let size = ruleOfferButton
        let y = (capsule.height - size.height) / 2
        let no = CGRect(x: capsule.width - contentInsetH - size.width, y: y,
                        width: size.width, height: size.height)
        let yes = no.offsetBy(dx: -(size.width + VeloraSpacing.s), dy: 0)
        return (yes, no)
    }

    /// The offer pill: icon, one line of question, two answers. Long mode or
    /// app names cut in the middle rather than push the answers off.
    static func ruleOfferWidth(mode: String, appName: String) -> CGFloat {
        let question = HUDRuleOfferView.question(mode: mode, appName: appName)
        let answers: CGFloat = 2 * ruleOfferButton.width + VeloraSpacing.s
        let wanted = contentInsetH * 2 + chipIconSide + VeloraSpacing.s
            + textWidth(question, font: .systemFont(ofSize: 12, weight: .medium))
            + chipTextSlack + VeloraSpacing.s + answers
        return min(max(wanted, 300), maxListeningWidth)
    }
}
