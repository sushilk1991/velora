import SwiftUI

/// One waveform-first capsule that truthfully reflects listening,
/// transcribing, success, and recovery states. Ordinary dictation stays
/// waveform-only; opaque Stream targets use the capsule for a non-mutating
/// live preview before one authoritative final insertion.
struct HUDView: View {
    @ObservedObject private var interfaceLocale = InterfaceLocale.shared
    private typealias ActionResultValue = (
        id: String,
        status: HUDState.ActionResultStatus,
        symbol: String,
        message: String,
        appName: String?
    )

    @ObservedObject var model: HUDModel

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var width: CGFloat
    @State private var height: CGFloat
    @State private var opacity: Double
    @State private var scale: CGFloat
    @State private var yOffset: CGFloat
    @State private var flashGreen = false
    @State private var showCheck = false
    @State private var hovering = false

    /// Seeds the animation state from the model's current state, so a view
    /// created mid-state (relaunch into standby, `--snapshot` rendering)
    /// starts visually correct instead of assuming "hidden".
    init(model: HUDModel) {
        self.model = model
        let metrics = Self.capsuleMetrics(
            for: model.state, context: model.sessionContext,
            standby: model.pointerOverStandby ? model.standbyContext : nil,
            timer: model.timerTier)
        _width = State(initialValue: metrics.size.width)
        _height = State(initialValue: metrics.size.height)
        _opacity = State(initialValue: metrics.visible ? 1 : 0)
        _scale = State(initialValue: metrics.visible ? 1 : 0.8)
        _yOffset = State(initialValue: metrics.visible ? 0 : 12)
    }

    /// The capsule's visual footprint per state. Shared with HUDPanel's hit
    /// testing so the interactive region always matches what's on screen —
    /// an oversized hit rect would swallow the frontmost app's clicks.
    static func capsuleMetrics(
        for state: HUDState, context: HUDSessionContext?,
        standby: HUDSessionContext? = nil,
        timer: HUDGeometry.TimerTier = .minutes
    ) -> (size: CGSize, visible: Bool) {
        switch state {
        case .hidden:
            return (CGSize(width: HUDGeometry.minListeningWidth, height: HUDGeometry.height), false)
        case .standby:
            if let standby {
                return (
                    CGSize(
                        width: HUDGeometry.standbyExpandedWidth(standby),
                        height: HUDGeometry.standbyExpandedHeight),
                    true)
            }
            return (HUDGeometry.standbySize, true)
        case .listening, .transcribing:
            if context?.livePreview == true {
                return (
                    CGSize(
                        width: HUDGeometry.maxListeningWidth,
                        height: HUDGeometry.liveCardHeight),
                    true)
            }
            let width = min(
                max(
                    HUDGeometry.controlRowWidth(
                        chipWidth: HUDGeometry.chipWidth(for: context), timer: timer),
                    HUDGeometry.minListeningWidth),
                HUDGeometry.maxListeningWidth)
            return (CGSize(width: width, height: HUDGeometry.height), true)
        case .meetingSuggestion, .meetingEnd:
            return (
                CGSize(width: HUDGeometry.meetingPromptWidth, height: HUDGeometry.height),
                true)
        case .meeting:
            return (CGSize(width: HUDGeometry.meetingWidth, height: HUDGeometry.height), true)
        case .inserted:
            return (CGSize(width: HUDGeometry.insertedDiameter, height: HUDGeometry.height), true)
        case .error(let message), .meetingFailure(_, let message):
            return (
                CGSize(
                    width: HUDGeometry.errorWidth(for: message),
                    height: HUDGeometry.height),
                true)
        case .learned(let wrong, let right):
            var value = HUDGeometry.contentInsetH * 2 + 14 + 12 + VeloraSpacing.s * 4
            value += HUDGeometry.textWidth(wrong, font: HUDGeometry.bodyFont)
            value += HUDGeometry.textWidth(right, font: HUDGeometry.bodyFont)
            value += HUDGeometry.textWidth("· Learned", font: HUDGeometry.bodyFont)
            return (CGSize(width: min(max(value, 190), 380), height: HUDGeometry.height), true)
        case .notice(_, let message):
            var value = HUDGeometry.contentInsetH * 2 + 14 + VeloraSpacing.s
            value += HUDGeometry.textWidth(message, font: HUDGeometry.bodyFont)
            return (
                CGSize(
                    width: min(max(value, 160), HUDGeometry.maxListeningWidth),
                    height: HUDGeometry.height),
                true)
        case .actionResult(_, _, _, let message, let appName):
            return (
                CGSize(
                    width: Self.actionResultWidth(message: message, appName: appName),
                    height: HUDGeometry.height),
                true)
        case .diff(_, _, let segments):
            let text = TextDiff.displayRuns(segments).map(\.text).joined()
            return (
                CGSize(
                    width: HUDGeometry.diffWidth,
                    height: HUDGeometry.diffHeight(lines: HUDGeometry.diffLines(text))),
                true)
        case .ruleOffer(let mode, let appName, _):
            return (
                CGSize(
                    width: HUDGeometry.ruleOfferWidth(mode: mode, appName: appName),
                    height: HUDGeometry.height),
                true)
        }
    }

    /// The capsule for the model as it stands, every input the width reads.
    private func liveMetrics(for state: HUDState) -> (size: CGSize, visible: Bool) {
        Self.capsuleMetrics(
            for: state, context: model.sessionContext,
            standby: model.pointerOverStandby ? model.standbyContext : nil,
            timer: model.timerTier)
    }

    private static func actionResultWidth(message: String, appName: String?) -> CGFloat {
        var value = HUDGeometry.contentInsetH * 2 + 14 + VeloraSpacing.s
        value += HUDGeometry.textWidth(message, font: HUDGeometry.bodyFont)
        if let appName, !appName.isEmpty {
            return HUDGeometry.maxListeningWidth
        }
        return min(max(value, 240), HUDGeometry.maxListeningWidth)
    }

    var body: some View {
        ZStack(alignment: panelAlignment) {
            capsule
                .padding(.horizontal, HUDGeometry.panelEdgePadding)
            if let strip = model.strip {
                HUDModeStripView(
                    strip: strip,
                    onPick: { model.onStripPick?($0) },
                    onHover: { model.onStripHover?($0) })
                    .padding(.horizontal, HUDGeometry.panelEdgePadding)
                    .offset(y: stripOffset)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(
            width: HUDPanel.panelSize.width,
            height: HUDPanel.panelSize.height,
            alignment: panelAlignment)
        .animation(reduceMotion ? nil : VeloraMotion.modeSwitch, value: model.strip != nil)
        .onChange(of: model.state) { old, new in
            transition(from: old, to: new)
        }
        // The capsule's width is the model's, not a copy that only moves on a
        // state change: a mode renamed by the route, a pick on the strip, a
        // new app in front, the pointer over the idle pill, the timer rolling
        // past an hour. Anything that changes what the row holds resizes the
        // capsule with it, so the content never outgrows its frame.
        .onChange(of: liveSize) { _, size in
            guard followsLiveSize else { return }
            withAnimation(reduceMotion ? nil : VeloraMotion.modeSwitch) {
                width = size.width
                height = size.height
            }
        }
    }

    /// Where the strip sits relative to the capsule's centre: just above it,
    /// or just below near the top of a screen.
    private var stripOffset: CGFloat {
        let reach = height / 2 + HUDGeometry.stripGap + HUDGeometry.stripHeight / 2
        return model.stripAbove ? -reach : reach
    }

    private var liveSize: CGSize { liveMetrics(for: model.state).size }

    private var followsLiveSize: Bool {
        switch model.state {
        case .standby, .listening, .transcribing: return true
        default: return false
        }
    }

    /// Corner presets anchor the capsule to the panel edge so width changes
    /// grow inward from the screen edge instead of expanding symmetrically.
    private var panelAlignment: Alignment {
        switch model.edge {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    // MARK: - Capsule

    private var capsule: some View {
        ZStack {
            background
                .clipShape(HUDGeometry.surface)
            HUDAuroraOverlay(active: model.state == .transcribing)
                .frame(width: width, height: height)
                .clipShape(HUDGeometry.surface)
            content
                .frame(width: width, height: height)
                .clipShape(HUDGeometry.surface)
            topSpecularRim
            border
            listeningRing
        }
        .frame(width: width, height: height)
        .compositingGroup()
        .shadow(color: .black.opacity(0.46), radius: 24, x: 0, y: 10)
        .shadow(color: .black.opacity(0.24), radius: 6, x: 0, y: 2)
        .scaleEffect(scale)
        .offset(y: yOffset)
        .opacity(opacity)
        .onHover { hovering = $0 }
        .animation(VeloraMotion.quick, value: hovering)
        .accessibilityElement(children: usesContainedAccessibility ? .contain : .ignore)
        .accessibilityLabel(meetingAccessibilityLabel)
        .accessibilityHint(meetingAccessibilityHint)
        // No `.help` here: it doubles as the accessibility hint, and an
        // empty one blanked the hints above. HUDPanel owns the tooltip.
    }

    @ViewBuilder private var background: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: HUDGeometry.surface)
        } else {
            HUDGeometry.surface.fill(.ultraThinMaterial)
        }
        // Obsidian Glass surface: deep neutral graphite without muddy blue cast,
        // keeping a crisp dark contrast contract over both light and dark apps.
        HUDGeometry.surface.fill(HUDPalette.obsidian.opacity(reduceTransparency ? 0.97 : 0.88))
        HUDGeometry.surface.fill(Color.white.opacity(hovering ? 0.045 : 0))
    }

    private var topSpecularRim: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [.clear, HUDPalette.specularHighlight, .clear],
                startPoint: .leading,
                endPoint: .trailing)
                .frame(height: 1)
                .padding(.horizontal, 18)
            Spacer(minLength: 0)
        }
        .frame(width: width, height: height)
        .clipShape(HUDGeometry.surface)
        .allowsHitTesting(false)
    }

    private var isAutoSendArmed: Bool {
        model.sessionContext?.autoSend == true
            && model.sessionContext?.autoSendGuarded != true
            && (model.state == .listening || model.state == .transcribing)
    }

    private var border: some View {
        HUDGeometry.surface.strokeBorder(
            isAutoSendArmed
                ? VeloraBrand.sky.color.opacity(0.62)
                : (hovering ? HUDPalette.hairlineHover : HUDPalette.hairline),
            lineWidth: isAutoSendArmed ? 1.25 : 1)
    }

    /// Subtle orbiting perimeter light while listening or finalizing at native
    /// display refresh. Pauses immediately when inactive.
    private var listeningRing: some View {
        let active = isListening || model.state == .transcribing
        return TimelineView(.animation(paused: !active)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let angle = Angle.degrees(time.truncatingRemainder(dividingBy: 5.5) / 5.5 * 360)
            HUDGeometry.surface.strokeBorder(
                AngularGradient(
                    gradient: Gradient(colors: [
                        .clear,
                        .clear,
                        VeloraBrand.sky.color.opacity(0.45),
                        HUDPalette.auroraMid.opacity(0.55),
                        .clear,
                        .clear,
                    ]),
                    center: .center,
                    angle: angle),
                lineWidth: 1.25)
        }
        .opacity(active ? (isAutoSendArmed ? 0.65 : (model.state == .transcribing ? 0.72 : 0.36)) : 0)
        .animation(VeloraMotion.standard, value: active)
    }

    private var content: some View {
        ZStack {
            standbyContent
                .opacity(isStandby ? 1 : 0)
                .allowsHitTesting(isStandby)
            recordingContent
                .opacity(recordingContentOpacity)
                .allowsHitTesting(recordingContentOpacity > 0)
            meetingSuggestionContent
                .opacity(isMeetingSuggestion ? 1 : 0)
                .allowsHitTesting(isMeetingSuggestion)
            meetingContent
                .opacity(isMeetingRecording ? 1 : 0)
                .allowsHitTesting(isMeetingRecording)
            meetingEndContent
                .opacity(isMeetingEnd ? 1 : 0)
                .allowsHitTesting(isMeetingEnd)
            checkmark
                .allowsHitTesting(false)
            errorContent
                .opacity(isError ? 1 : 0)
                .allowsHitTesting(isError)
            learnedContent
                .opacity(isLearned ? 1 : 0)
                .allowsHitTesting(isLearned)
            noticeContent
                .opacity(isNotice ? 1 : 0)
                .allowsHitTesting(isNotice)
            diffContent
                .opacity(isDiff ? 1 : 0)
                .allowsHitTesting(isDiff)
            actionResultContent
                .opacity(isActionResult ? 1 : 0)
                .allowsHitTesting(isActionResult)
            ruleOfferContent
                .opacity(isRuleOffer ? 1 : 0)
                .allowsHitTesting(isRuleOffer)
        }
    }

    // MARK: - Standby pill

    /// The persistent idle pill: the brand waveform glyph, warming up on hover
    /// to say "click me". With the pointer over it the pill widens to name the
    /// app in front and the mode that app will get; clicking that chip opens
    /// the mode strip, clicking anywhere else dictates.
    private var standbyContent: some View {
        let glyph = Image(systemName: "waveform")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(
                hovering && isStandby
                    ? AnyShapeStyle(VeloraBrand.iconGradient)
                    : AnyShapeStyle(hudSecondaryText))
        return Group {
            if model.pointerOverStandby, let context = model.standbyContext {
                HStack(spacing: VeloraSpacing.s) {
                    chipButton(
                        context, iconSide: HUDGeometry.standbyIconSide,
                        limit: HUDGeometry.standbyChipLimit - (
                            context.appIcon != nil
                                ? HUDGeometry.standbyIconSide - HUDGeometry.chipIconSide : 0),
                        showsSite: false)
                    glyph.frame(width: HUDGeometry.standbyGlyphWidth)
                }
                .padding(.horizontal, HUDGeometry.standbyInset)
                .id(standbyIdentity(context))
                .transition(.opacity)
            } else {
                glyph
            }
        }
        .animation(reduceMotion ? nil : VeloraMotion.modeSwitch, value: standbyIdentity(model.standbyContext))
    }

    private func standbyIdentity(_ context: HUDSessionContext?) -> String {
        context.map { "\($0.appID ?? "")|\($0.modeName)" } ?? ""
    }

    // MARK: - Listening and transcribing

    @ViewBuilder private var recordingContent: some View {
        if model.state == .transcribing && model.showsMultiStepProgress {
            transcribeContent
        } else if model.sessionContext?.livePreview == true
                    || !model.liveTranscript.isEmpty {
            livePreviewContent
        } else {
            recordingControls
        }
    }

    private var transcribeContent: some View {
        HStack(spacing: VeloraSpacing.s) {
            Image(systemName: "waveform")
                .foregroundStyle(VeloraBrand.iconGradient)
            Text(Self.processingLabel(
                progress: L10n.text(model.transcribeProgress),
                mode: model.sessionContext?.modeName))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hudPrimaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .frame(width: desiredListeningSize.width, height: desiredListeningSize.height)
    }

    /// "Transcribing… · Email": the step, and the mode doing the work.
    static func processingLabel(progress: String, mode: String?) -> String {
        guard let mode, !mode.isEmpty else { return progress }
        return "\(progress) · \(mode)"
    }

    private var livePreviewContent: some View {
        let context = model.sessionContext
        let autoSend = context?.autoSend == true
        let autoSendGuarded = context?.autoSendGuarded == true
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: VeloraSpacing.m) {
                LiveStreamingTranscriptView(
                    confirmed: model.liveConfirmed.isEmpty && model.liveTentative.isEmpty
                        ? model.liveTranscript : model.liveConfirmed,
                    tentative: model.liveTentative,
                    placeholder: L10n.text("Listening…"),
                    isListening: isListening,
                    primaryColor: hudPrimaryText,
                    secondaryColor: hudSecondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                CompactLiveWaveformView(
                    levels: model.levels,
                    active: isListening,
                    settling: model.state == .transcribing)
                    .padding(.top, 2)
            }
            .padding(.horizontal, HUDGeometry.contentInsetH)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Rectangle()
                .fill(Color.white.opacity(0.075))
                .frame(height: 1)

            HStack(spacing: VeloraSpacing.s) {
                liveCardDot(armed: autoSend && !autoSendGuarded)
                liveChip(context)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.065))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
                contextBadgeRow
                if let badge = model.activeInputBadge, !badge.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(VeloraStatus.success)
                            .frame(width: 5, height: 5)
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(hudSecondaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule().fill(Color.white.opacity(0.06))
                    )
                    .overlay(
                        Capsule().strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
                }
                Spacer(minLength: 0)
                timerText
                    .opacity(isListening ? 1 : 0)
                if autoSend && !autoSendGuarded {
                    Text(L10n.text(model.state == .transcribing ? "Sending ↵…" : "Release to Send ↵"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(VeloraBrand.skyLink.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(VeloraBrand.sky.color.opacity(0.18))
                        )
                        .overlay(
                            Capsule().strokeBorder(VeloraBrand.sky.color.opacity(0.38), lineWidth: 1)
                        )
                } else if autoSend && autoSendGuarded {
                    Text(L10n.text("Paste only"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(VeloraStatus.warning)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(VeloraStatus.warning.opacity(0.16))
                        )
                } else if isListening, let sendLabel = context?.sendShortcutLabel, !sendLabel.isEmpty {
                    if model.inRecordingSendPendingCount > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(L10n.text("Sending…"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(VeloraBrand.skyLink.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(VeloraBrand.sky.color.opacity(0.18))
                        )
                        .overlay(
                            Capsule().strokeBorder(VeloraBrand.sky.color.opacity(0.38), lineWidth: 1)
                        )
                    } else if let flash = model.inRecordingSendFlash {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(L10n.text(flash))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(VeloraStatus.success)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(VeloraStatus.success.opacity(0.16))
                        )
                        .overlay(
                            Capsule().strokeBorder(VeloraStatus.success.opacity(0.36), lineWidth: 1)
                        )
                    } else {
                        HStack(spacing: 5) {
                            Text(L10n.text("Send"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(VeloraBrand.skyLink.color)
                            Text(sendLabel)
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(hudPrimaryText)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color.white.opacity(0.14))
                                )
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(VeloraBrand.sky.color.opacity(0.16))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(VeloraBrand.sky.color.opacity(0.34), lineWidth: 0.75)
                        )
                    }
                }
                Text(L10n.text("Esc"))
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(hudSecondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
                    )
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(HUDPalette.footerWash)
        }
        .frame(
            width: HUDGeometry.maxListeningWidth,
            height: HUDGeometry.liveCardHeight)
    }

    private func liveCardDot(armed: Bool) -> some View {
        TimelineView(.animation(paused: !isListening)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.8) / 1.8
            let ringScale = 0.8 + 0.65 * phase
            let ringOpacity = (1 - phase) * 0.45
            let coreColor = armed ? VeloraBrand.sky.color : HUDPalette.meetingMic
            ZStack {
                Circle()
                    .fill(coreColor.opacity(isListening ? ringOpacity : 0))
                    .scaleEffect(ringScale)
                Circle()
                    .fill(coreColor)
                    .shadow(color: coreColor.opacity(0.55), radius: 4)
                    .frame(width: 6.5, height: 6.5)
                    .opacity(isListening ? 1 : 0.35)
            }
        }
        .frame(width: 12, height: 12)
    }

    private var recordingControls: some View {
        ZStack(alignment: .topLeading) {
            compactChip
                .frame(
                    width: contextChipWidth,
                    height: HUDGeometry.waveformSize.height,
                    alignment: .leading)
                .position(
                    x: HUDGeometry.contentInsetH + contextChipWidth / 2,
                    y: HUDGeometry.waveformSize.height / 2)
            HStack(spacing: VeloraSpacing.s) {
                recordingDot
                WaveformView(
                    levels: model.levels,
                    settle: model.state == .transcribing,
                    flashGreen: flashGreen,
                    active: isRecordingActive)
            }
            .frame(
                width: HUDGeometry.recordingClusterWidth,
                height: HUDGeometry.waveformSize.height)
            .position(
                x: recordingClusterCenterX,
                y: HUDGeometry.waveformSize.height / 2)
            timerText
                .frame(
                    width: currentTimerWidth,
                    height: HUDGeometry.waveformSize.height,
                    alignment: .trailing)
                .position(
                    x: desiredListeningWidth
                        - HUDGeometry.contentInsetH
                        - currentTimerWidth / 2,
                    y: HUDGeometry.waveformSize.height / 2)
                .opacity(isListening ? 1 : 0)
        }
        .frame(
            width: desiredListeningWidth,
            height: HUDGeometry.waveformSize.height)
        .padding(.vertical, HUDGeometry.contentInsetV)
        // Cluster and timer follow the capsule's spring instead of jumping to
        // their new places while the capsule is still on its way.
        .animation(reduceMotion ? nil : VeloraMotion.modeSwitch, value: desiredListeningWidth)
    }

    // MARK: - Meeting recording

    private var meetingSuggestionValue: (title: String, source: String) {
        if case .meetingSuggestion(let title, let source) = model.state {
            return (title, source)
        }
        return ("Meeting", "Call")
    }

    private var meetingSuggestionContent: some View {
        let value = meetingSuggestionValue
        return HStack(spacing: VeloraSpacing.s) {
            Image(systemName: "video.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemYellow))
                .frame(
                    width: HUDGeometry.meetingPromptIconSide,
                    height: HUDGeometry.meetingPromptIconSide)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(value.source) · \(value.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(hudPrimaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(L10n.text("Local mic + Mac audio · Tell everyone"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(hudSecondaryText)
                    .lineLimit(1)
            }
            .frame(width: 210, alignment: .leading)
            meetingPrimaryButton("Start Notes") {
                model.onMeetingSuggestionAccept?()
            }
                .help(MeetingCoordinator.consentDescription)
                .accessibilityLabel(L10n.text("Start meeting notes"))
            Button { model.onMeetingSuggestionDismiss?() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(hudSecondaryText)
            .help(L10n.text("Not Now"))
            .accessibilityLabel(L10n.text("Dismiss meeting suggestion"))
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: HUDGeometry.meetingPromptWidth)
    }

    private var meetingValue: (title: String, systemAudio: Bool)? {
        if case .meeting(let title, let systemAudio) = model.state {
            return (title, systemAudio)
        }
        return nil
    }

    private var meetingContent: some View {
        let hasSystem = meetingValue?.systemAudio ?? true
        return HStack(spacing: VeloraSpacing.s) {
            MeetingDualWaveformView(
                levels: model.levels,
                active: isMeetingRecording,
                showsSystem: hasSystem)
            VStack(alignment: .leading, spacing: 1) {
                Text(meetingValue?.title ?? L10n.text("Meeting"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(hudPrimaryText)
                    .lineLimit(1)
                if meetingValue?.systemAudio == false {
                    Text(MeetingCoordinator.sourcesLabel(systemAudio: false))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(VeloraStatus.warning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            timerText
                .frame(width: 46, alignment: .trailing)
            Button { model.onMeetingStop?() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(HUDPalette.meetingMic)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(HUDPalette.meetingMic.opacity(0.18))
                    )
                    .overlay(
                        Circle().strokeBorder(HUDPalette.meetingMic.opacity(0.36), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help(L10n.text("Stop meeting recording"))
            .accessibilityLabel(L10n.text("Stop meeting recording"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: HUDGeometry.meetingWidth)
    }

    private var meetingEndTitle: String {
        if case .meetingEnd(let title, _) = model.state { return title }
        return L10n.text("Meeting")
    }

    private var meetingEndSilent: Bool {
        if case .meetingEnd(_, let silent) = model.state { return silent }
        return false
    }

    private var meetingEndHeading: String {
        if meetingEndSilent { return L10n.text("Meeting silent?") }
        return model.meetingEndCountdownRemaining != nil
            ? L10n.text("Meeting ended") : L10n.text("Meeting ended?")
    }

    private var meetingEndContent: some View {
        let remaining = model.meetingEndCountdownRemaining
        let total = max(1, model.meetingEndCountdownTotal)
        let fraction = remaining.map { CGFloat(max(0, min(total, $0))) / CGFloat(total) }
        return ZStack(alignment: .bottomLeading) {
            HStack(spacing: VeloraSpacing.s) {
                Image(systemName: meetingEndSilent ? "speaker.slash.circle.fill"
                    : remaining != nil ? "phone.down.circle.fill" : "questionmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(VeloraStatus.warning)
                    .frame(
                        width: HUDGeometry.meetingPromptIconSide,
                        height: HUDGeometry.meetingPromptIconSide)
                VStack(alignment: .leading, spacing: 1) {
                    Text(meetingEndHeading)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hudPrimaryText)
                    if let remaining {
                        Text(String(format: L10n.text("Finishing in %ds"), remaining))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(hudSecondaryText)
                            .lineLimit(1)
                    } else {
                        Text(meetingEndTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(hudSecondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(width: 128, alignment: .leading)
                Button(L10n.text("Keep Recording")) { model.onMeetingEndKeep?() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hudSecondaryText)
                    .accessibilityLabel(L10n.text("Keep recording meeting"))
                meetingPrimaryButton(remaining != nil ? "End Now" : "Finish Notes") {
                    model.onMeetingEndConfirm?()
                }
                    .accessibilityLabel(L10n.text("Stop meeting and create notes"))
                Button { model.onMeetingEndDiscard?() } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 20)
                }
                .buttonStyle(.plain)
                .foregroundStyle(hudSecondaryText)
                .help(L10n.text("Discard meeting recording…"))
                .accessibilityLabel(L10n.text("Discard meeting recording"))
            }
            .padding(.horizontal, HUDGeometry.contentInsetH)
            .padding(.vertical, HUDGeometry.contentInsetV)
            .frame(width: HUDGeometry.meetingPromptWidth)

            if let fraction {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [VeloraStatus.warning, HUDPalette.meetingMic],
                                startPoint: .leading,
                                endPoint: .trailing)
                        )
                        .frame(width: proxy.size.width * fraction, height: 2.5)
                        .animation(.linear(duration: 0.95), value: fraction)
                }
                .frame(height: 2.5)
                .allowsHitTesting(false)
            }
        }
        .frame(width: HUDGeometry.meetingPromptWidth, height: HUDGeometry.height)
    }

    private func meetingPrimaryButton(
        _ title: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.88))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    Color.white.opacity(0.94),
                    in: RoundedRectangle(cornerRadius: VeloraRadius.tile, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var recordingDot: some View {
        TimelineView(.animation(paused: !isListening)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.8) / 1.8
            let dotOpacity = 0.55 + 0.45 * (0.5 + 0.5 * cos(phase * 2 * .pi))
            Circle()
                .fill(HUDPalette.meetingMic)
                .shadow(color: HUDPalette.meetingMic.opacity(0.45), radius: 3)
                .opacity(isListening ? dotOpacity : 0)
        }
        .frame(width: HUDGeometry.dotDiameter, height: HUDGeometry.dotDiameter)
    }

    private var contextChipWidth: CGFloat {
        HUDGeometry.chipWidth(for: model.sessionContext)
    }

    private var recordingInnerWidth: CGFloat {
        desiredListeningWidth - HUDGeometry.contentInsetH * 2
    }

    private var currentTimerWidth: CGFloat {
        HUDGeometry.textWidth(
            Self.elapsedString(seconds: model.displayedElapsedSeconds),
            font: HUDGeometry.timerFont)
    }

    private var recordingClusterCenterX: CGFloat {
        HUDGeometry.contentInsetH + HUDGeometry.recordingClusterCenterX(
            innerWidth: recordingInnerWidth,
            chipWidth: contextChipWidth,
            timerWidth: currentTimerWidth)
    }

    /// The chip on the compact pill: app icon, mode, and (with a website
    /// rule) the site under it. A button while the mode can be changed.
    @ViewBuilder private var compactChip: some View {
        if let context = model.sessionContext {
            chipButton(
                context, iconSide: HUDGeometry.chipIconSide,
                limit: HUDGeometry.maximumChipWidth, showsSite: true)
                .id(chipIdentity(context))
                .transition(chipTransition)
                .animation(reduceMotion ? nil : VeloraMotion.modeSwitch, value: chipIdentity(context))
        }
    }

    /// The chip in the live card's footer, inside its own rounded plate.
    @ViewBuilder private func liveChip(_ context: HUDSessionContext?) -> some View {
        if let context {
            chipButton(
                context, iconSide: HUDGeometry.chipIconSide,
                limit: HUDGeometry.liveChipLimit, showsSite: true)
                .id(chipIdentity(context))
                .transition(chipTransition)
                .animation(reduceMotion ? nil : VeloraMotion.modeSwitch, value: chipIdentity(context))
        }
    }

    /// A new app or mode: the old chip lifts away as it blurs out and the
    /// new one settles up into place as it sharpens, so the label morphs
    /// rather than blinks. Reduced motion keeps the plain cross-fade.
    private var chipTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .modifier(
                active: HUDChipMorph(blur: 3, offset: 4, opacity: 0),
                identity: HUDChipMorph(blur: 0, offset: 0, opacity: 1)),
            removal: .modifier(
                active: HUDChipMorph(blur: 3, offset: -4, opacity: 0),
                identity: HUDChipMorph(blur: 0, offset: 0, opacity: 1)))
    }

    private func chipIdentity(_ context: HUDSessionContext) -> String {
        "\(context.appID ?? "")|\(context.modeName)|\(context.siteName ?? "")"
    }

    @ViewBuilder private func chipButton(
        _ context: HUDSessionContext, iconSide: CGFloat, limit: CGFloat, showsSite: Bool
    ) -> some View {
        let label = chipLabel(context, iconSide: iconSide, limit: limit, showsSite: showsSite)
        if context.switchable {
            Button { model.onChipTap?() } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: L10n.text("Mode: %@. Choose another"), context.modeName))
        } else {
            label.help(model.routeStatus)
        }
    }

    private func chipLabel(
        _ context: HUDSessionContext, iconSide: CGFloat, limit: CGFloat, showsSite: Bool
    ) -> some View {
        let hasIcon = context.appIcon != nil
        let site = showsSite ? context.siteName : nil
        let labelWidth = HUDGeometry.chipLabelWidth(
            modeName: context.modeName, siteName: site, hasIcon: hasIcon,
            switchable: context.switchable, limit: limit)
        return HStack(spacing: 0) {
            if let icon = context.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: iconSide, height: iconSide)
                    .clipShape(RoundedRectangle(
                        cornerRadius: HUDGeometry.chipIconCornerRadius,
                        style: .continuous))
                    .padding(.trailing, VeloraSpacing.xs)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(context.modeName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hudSecondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let site {
                    Text(site)
                        .font(Font(HUDGeometry.siteFont))
                        .foregroundStyle(hudSecondaryText.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(width: labelWidth, alignment: .leading)
            if context.switchable {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(hudSecondaryText.opacity(0.7))
                    .frame(width: HUDGeometry.chipChevronWidth)
                    .padding(.leading, HUDGeometry.chipChevronGap)
            }
        }
    }

    /// App, Sel, Clip: lit when that context reached this dictation.
    private var contextBadgeRow: some View {
        let badges = model.contextBadges
        return HStack(spacing: 3) {
            contextBadge("App", lit: badges.app)
            contextBadge("Sel", lit: badges.selection)
            contextBadge("Clip", lit: badges.clipboard)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.contextBadgeSummary(badges))
    }

    private func contextBadge(_ title: String, lit: Bool) -> some View {
        Text(L10n.text(title))
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(lit ? VeloraBrand.skyLink.color : Color.white.opacity(0.34))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(lit ? VeloraBrand.sky.color.opacity(0.18) : Color.white.opacity(0.05)))
            .animation(reduceMotion ? nil : VeloraMotion.quick, value: lit)
    }

    static func contextBadgeSummary(_ badges: HUDContextBadges) -> String {
        let used = [
            badges.app ? "app" : nil, badges.selection ? "selected text" : nil,
            badges.clipboard ? "clipboard" : nil,
        ].compactMap { $0 }
        return used.isEmpty ? "No context sent" : "Context: " + used.joined(separator: ", ")
    }

    private var timerText: some View {
        Text(Self.elapsedString(seconds: model.displayedElapsedSeconds))
            .font(Font(HUDGeometry.timerFont))
            .foregroundStyle(hudSecondaryText)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    static func elapsedString(seconds: Int) -> String {
        let value = max(0, seconds)
        if value >= 3_600 {
            return String(
                format: "%d:%02d:%02d",
                value / 3_600, (value % 3_600) / 60, value % 60)
        }
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    // MARK: - Success

    private var checkmark: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(hudPrimaryText)
            .symbolEffect(.bounce, value: showCheck)
            .opacity(showCheck ? 1 : 0)
            .scaleEffect(showCheck ? 1 : 0.5)
    }

    // MARK: - Error

    private var errorMessage: String {
        switch model.state {
        case .error(let message), .meetingFailure(_, let message): return message
        default: return ""
        }
    }

    private var meetingFailureID: String? {
        if case .meetingFailure(let meetingID, _) = model.state { return meetingID }
        return nil
    }

    private var errorCapsuleWidth: CGFloat {
        HUDGeometry.errorWidth(for: errorMessage)
    }

    private var errorContent: some View {
        HStack(spacing: VeloraSpacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemYellow))
            Text(errorMessage)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(hudPrimaryText)
            Spacer(minLength: 0)
            if let meetingID = meetingFailureID {
                Button(L10n.text("Open")) { model.onMeetingFailureOpen?(meetingID) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Button(L10n.text("Retry")) { model.onMeetingFailureRetry?(meetingID) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            } else {
                Button(model.retryTitle) { model.onRetry?() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: errorCapsuleWidth)
    }

    // MARK: - Learned correction

    private var learnedPair: (wrong: String, right: String) {
        if case .learned(let wrong, let right) = model.state { return (wrong, right) }
        return ("", "")
    }

    private var learnedContent: some View {
        let pair = learnedPair
        return HStack(spacing: VeloraSpacing.s) {
            // DESIGN.md §7: a learned word is `pencil.line`, and apricot marks
            // "learned" moments (the pill is always dark, so plain apricot).
            Image(systemName: "pencil.line")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeloraBrand.apricot.color)
                .symbolEffect(.bounce, value: isLearned)
            Text(pair.wrong)
                .font(.system(size: 12, weight: .medium))
                .strikethrough(true, color: VeloraStatus.danger.opacity(0.85))
                .foregroundStyle(hudSecondaryText)
                .lineLimit(1)
            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hudSecondaryText)
            Text(pair.right)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hudPrimaryText)
                .lineLimit(1)
            Text(L10n.text("· Learned"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Self.learnedTextColor(for: colorSchemeContrast).color)
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: learnedWidth)
    }

    private var learnedWidth: CGFloat {
        Self.capsuleMetrics(for: model.state, context: nil).size.width
    }

    // MARK: - Notice

    private var noticeParts: (symbol: String, message: String) {
        if case .notice(let symbol, let message) = model.state { return (symbol, message) }
        return ("", "")
    }

    private var noticeContent: some View {
        let parts = noticeParts
        return HStack(spacing: VeloraSpacing.s) {
            Image(systemName: parts.symbol.isEmpty ? "checkmark.circle.fill" : parts.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeloraBrand.sky.color)
                .symbolEffect(.bounce, value: isNotice)
            Text(parts.message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hudPrimaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: noticeWidth)
    }

    private var noticeWidth: CGFloat {
        Self.capsuleMetrics(for: model.state, context: nil).size.width
    }

    // MARK: - Proofread diff

    private var diffParts: (symbol: String, message: String, segments: [TextDiff.Segment]) {
        if case .diff(let symbol, let message, let segments) = model.state {
            return (symbol, message, segments)
        }
        return ("", "", [])
    }

    /// The outcome line over the changed words. Deletions are struck
    /// through in red, insertions green, each on a tinted ground so a
    /// one-letter fix still stands out; unchanged context stays secondary.
    ///
    ///   ╭─────────────────────────────────────────────╮
    ///   │ ✓ Spelling and grammar fixed                │
    ///   │ ~Their~ They're going ~too~ to the …        │
    ///   ╰─────────────────────────────────────────────╯
    private var diffContent: some View {
        let parts = diffParts
        let runs = TextDiff.displayRuns(parts.segments)
        let size = Self.capsuleMetrics(for: model.state, context: nil).size
        return VStack(alignment: .leading, spacing: HUDGeometry.diffRowGap) {
            HStack(spacing: VeloraSpacing.s) {
                Image(systemName: parts.symbol.isEmpty ? "checkmark.circle.fill" : parts.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeloraBrand.sky.color)
                Text(parts.message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hudPrimaryText)
                    .lineLimit(1)
            }
            .frame(height: HUDGeometry.diffLineHeight)
            Text(diffText(runs))
                .font(.system(size: 12, weight: .medium))
                .lineLimit(HUDGeometry.diffLines(runs.map(\.text).joined()))
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, HUDGeometry.contentInsetH)
        .padding(.vertical, HUDGeometry.contentInsetV)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func diffText(_ runs: [TextDiff.Segment]) -> AttributedString {
        var text = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            switch run.kind {
            case .same:
                piece.swiftUI.foregroundColor = hudSecondaryText
            case .removed:
                piece.swiftUI.foregroundColor = HUDDiffPalette.removedText
                piece.swiftUI.backgroundColor = HUDDiffPalette.removedGround
                piece.swiftUI.strikethroughStyle = Text.LineStyle(
                    pattern: .solid, color: HUDDiffPalette.removedText)
            case .added:
                piece.swiftUI.foregroundColor = HUDDiffPalette.addedText
                piece.swiftUI.backgroundColor = HUDDiffPalette.addedGround
            }
            text += piece
        }
        return text
    }

    /// VoiceOver reads the changes as pairs: "Their to They're, too to to".
    static func diffSummary(_ segments: [TextDiff.Segment]) -> String {
        var phrases: [String] = []
        var pendingRemoval: String?
        for segment in segments {
            switch segment.kind {
            case .removed:
                if let removal = pendingRemoval {
                    phrases.append("removed \(removal)")
                }
                pendingRemoval = segment.text
            case .added:
                if let removal = pendingRemoval {
                    phrases.append("\(removal) to \(segment.text)")
                } else {
                    phrases.append("added \(segment.text)")
                }
                pendingRemoval = nil
            case .same:
                if let removal = pendingRemoval {
                    phrases.append("removed \(removal)")
                }
                pendingRemoval = nil
            }
        }
        if let removal = pendingRemoval {
            phrases.append("removed \(removal)")
        }
        return phrases.joined(separator: ", ")
    }

    // MARK: - Action result

    private var actionResultValue: ActionResultValue? {
        if case .actionResult(let id, let status, let symbol, let message, let appName) =
            model.state {
            return (id, status, symbol, message, appName)
        }
        return nil
    }

    @ViewBuilder private var actionResultContent: some View {
        if let value = actionResultValue {
            let appName = value.appName ?? ""
            ZStack(alignment: .trailing) {
                HStack(spacing: VeloraSpacing.s) {
                    Image(systemName: actionResultSymbol(for: value))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(actionResultColor(for: value.status))
                    Text(value.message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hudPrimaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.trailing, actionResultButtonWidth(appName: value.appName))
                HStack(spacing: VeloraSpacing.xs) {
                    Text(L10n.format("Open %@", appName))
                    Image(systemName: "arrow.up.forward.app")
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .fixedSize(horizontal: true, vertical: false)
                .opacity(appName.isEmpty ? 0 : 1)
            }
            .frame(width: actionResultWidth - HUDGeometry.contentInsetH * 2)
            .padding(.horizontal, HUDGeometry.contentInsetH)
            .padding(.vertical, HUDGeometry.contentInsetV)
            .frame(width: actionResultWidth, height: HUDGeometry.height)
            .contentShape(Capsule())
            .onTapGesture { openActionResult(value) }
            .accessibilityAddTraits(appName.isEmpty ? [] : .isButton)
            .accessibilityAction(named: Text(actionResultOpenLabel(value))) {
                openActionResult(value)
            }
        }
    }

    private func actionResultButtonWidth(appName: String?) -> CGFloat {
        guard let appName, !appName.isEmpty else { return 0 }
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        return HUDGeometry.textWidth("Open \(appName)", font: font)
            + 12
            + VeloraSpacing.s
            + VeloraSpacing.xs
    }

    private func actionResultOpenLabel(_ value: ActionResultValue) -> String {
        guard let appName = value.appName, !appName.isEmpty else {
            return L10n.text("Action Mode result")
        }
        return L10n.format("Open %@", appName)
    }

    private func openActionResult(_ value: ActionResultValue) {
        guard value.appName?.isEmpty == false else { return }
        model.onActionTargetOpen?(value.id)
    }

    private func actionResultSymbol(for value: ActionResultValue) -> String {
        if value.status == .unverified {
            return "exclamationmark.triangle.fill"
        }
        return value.symbol.isEmpty ? "checkmark.circle.fill" : value.symbol
    }

    private func actionResultColor(for status: HUDState.ActionResultStatus) -> Color {
        switch status {
        case .verified:
            return VeloraStatus.success
        case .ready:
            return Color(nsColor: .systemBlue)
        case .unverified:
            return VeloraStatus.warning
        }
    }

    private var actionResultWidth: CGFloat {
        Self.capsuleMetrics(for: model.state, context: nil).size.width
    }

    // MARK: - Rule offer

    @ViewBuilder private var ruleOfferContent: some View {
        if case .ruleOffer(let mode, let appName, let bundleID) = model.state {
            HUDRuleOfferView(
                mode: mode, appName: appName, bundleID: bundleID,
                width: Self.capsuleMetrics(for: model.state, context: nil).size.width,
                onAnswer: { model.onRuleOffer?($0) })
        }
    }

    private var isRuleOffer: Bool {
        if case .ruleOffer = model.state { return true }
        return false
    }

    // MARK: - State

    private var isListening: Bool { model.state == .listening }

    private var isStandby: Bool { model.state == .standby }

    private var isMeetingRecording: Bool {
        if case .meeting = model.state { return true }
        return false
    }

    private var isMeetingSuggestion: Bool {
        if case .meetingSuggestion = model.state { return true }
        return false
    }

    private var isMeetingEnd: Bool {
        if case .meetingEnd = model.state { return true }
        return false
    }

    private var usesContainedAccessibility: Bool {
        Self.containsAccessibility(for: model.state)
    }

    // Test seam: internal so Selftest can reach it.
    /// Whether VoiceOver walks into the capsule's children. States that carry
    /// their own buttons expose them; the rest read as one clickable pill.
    static func containsAccessibility(for state: HUDState) -> Bool {
        switch state {
        case .meetingSuggestion, .meeting, .meetingEnd, .meetingFailure, .actionResult,
             .error, .ruleOffer:
            return true
        default:
            return false
        }
    }

    private var meetingAccessibilityHint: String {
        Self.accessibilityHint(for: model.state)
    }

    // Test seam: internal so Selftest can reach it.
    /// The capsule's VoiceOver hint. States with their own buttons get
    /// none: VoiceOver reads the buttons, and "Click to stop dictation"
    /// was wrong for them.
    static func accessibilityHint(for state: HUDState) -> String {
        if containsAccessibility(for: state) {
            return ""
        }
        switch state {
        case .notice(_, let message) where message.contains("Esc cancels"):
            return L10n.text("Press Escape to cancel the running action")
        default:
            return state == .standby ? L10n.text("Click to start dictation") : L10n.text("Click to stop dictation")
        }
    }

    private var meetingAccessibilityLabel: String {
        switch model.state {
        case .meetingSuggestion(let title, let source):
            return "Meeting detected, \(source), \(title)"
        case .meeting(let title, let systemAudio):
            return "Recording \(title), \(MeetingCoordinator.sourcesLabel(systemAudio: systemAudio))"
        case .meetingEnd(let title, let silent):
            return silent ? "Meeting silent, \(title)" : "Meeting ended, \(title)"
        case .meetingFailure(_, let message), .error(let message):
            return message
        case .actionResult(_, let status, _, let message, let appName):
            let verification: String
            switch status {
            case .verified:
                verification = "Verified"
            case .ready:
                verification = "Ready"
            case .unverified:
                verification = "Not verified"
            }
            if let appName, !appName.isEmpty {
                return "\(verification), \(message), in \(appName)"
            }
            return "\(verification), \(message)"
        case .notice(_, let message):
            return message
        case .ruleOffer(let mode, let appName, _):
            return HUDRuleOfferView.question(mode: mode, appName: appName)
        case .diff(_, let message, let segments):
            return "\(message). \(Self.diffSummary(segments))"
        // The pill shows no status word while recording, so VoiceOver gets
        // the state's name. Not "Polishing": the engine may not run cleanup
        // (docs/plans/2026-07-11-hud-trust-recovery-design.md).
        case .listening:
            return L10n.text("Listening")
        case .transcribing:
            return Self.accessibilityStatus(for: model)
        default:
            return L10n.text("Velora dictation")
        }
    }

    static func accessibilityStatus(for model: HUDModel) -> String {
        // Ordinary transcription keeps the shipped VoiceOver name. Only the
        // visible multistep pill has a progress phrase to announce.
        return model.showsMultiStepProgress ? model.transcribeProgress : "Transcribing"
    }

    private var isRecordingActive: Bool {
        switch model.state {
        case .listening, .transcribing:
            return true
        case .inserted:
            return !showCheck
        default:
            return false
        }
    }

    private var isError: Bool {
        switch model.state {
        case .error, .meetingFailure: return true
        default: return false
        }
    }

    private var isLearned: Bool {
        if case .learned = model.state { return true }
        return false
    }

    private var isNotice: Bool {
        if case .notice = model.state { return true }
        return false
    }

    private var isActionResult: Bool {
        if case .actionResult = model.state { return true }
        return false
    }

    private var isDiff: Bool {
        if case .diff = model.state { return true }
        return false
    }

    private var recordingContentOpacity: Double {
        switch model.state {
        case .listening, .transcribing:
            return 1
        case .inserted:
            return showCheck ? 0 : 1
        default:
            return 0
        }
    }

    private var hudPrimaryText: Color {
        Color.white.opacity(colorSchemeContrast == .increased ? 1 : 0.96)
    }

    private var hudSecondaryText: Color {
        Color.white.opacity(colorSchemeContrast == .increased ? 0.92 : 0.76)
    }

    /// How far "· Learned" moves from apricot toward white under Increase
    /// Contrast, as `hudSecondaryText` lifts from 0.76 to 0.92 white.
    private static let learnedContrastLift = 0.4

    // Test seam: internal so Selftest can reach it.
    /// The "· Learned" text colour: apricot, lifted toward white when the
    /// user asks for more contrast.
    static func learnedTextColor(for contrast: ColorSchemeContrast) -> VeloraBrand.RGB {
        guard contrast == .increased else { return VeloraBrand.apricot }
        return VeloraBrand.lerp(
            VeloraBrand.apricot, VeloraBrand.RGB(r: 1, g: 1, b: 1), learnedContrastLift)
    }

    private var desiredListeningSize: CGSize {
        liveMetrics(for: .listening).size
    }

    private var desiredListeningWidth: CGFloat {
        desiredListeningSize.width
    }

    // MARK: - Transitions

    private func transition(from old: HUDState, to new: HUDState) {
        switch new {
        case .standby:
            if old.isHidden {
                resetInstant(
                    width: HUDGeometry.standbySize.width,
                    height: HUDGeometry.standbySize.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            } else {
                // Session just ended — the capsule shrinks back into the pill.
                flashGreen = false
                withAnimation(VeloraMotion.springSlow) {
                    width = HUDGeometry.standbySize.width
                    height = HUDGeometry.standbySize.height
                    showCheck = false
                }
            }

        case .listening:
            let size = desiredListeningSize
            if old == .standby {
                // The pill blooms into the listening capsule/card in place.
                withAnimation(VeloraMotion.spring) {
                    width = size.width
                    height = size.height
                }
            } else {
                resetInstant(width: size.width, height: size.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .transcribing:
            // Normal entry (from .listening): the waveform settles and
            // shimmers; dot, timer, and ring fade — no geometry change.
            // A mis-driven entry (the capsule was hidden or reshaped under a
            // live session, e.g. by a stale toast dismissal) must restore the
            // session capsule rather than stay invisible.
            if old != .listening && old != .transcribing {
                let size = desiredListeningSize
                resetInstant(width: size.width, height: size.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .meetingSuggestion, .meetingEnd:
            let target = HUDGeometry.meetingPromptWidth
            if old.isHidden {
                resetInstant(width: target, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            } else {
                withAnimation(VeloraMotion.spring) {
                    width = target
                    height = HUDGeometry.height
                    showCheck = false
                }
            }

        case .meeting:
            let target = HUDGeometry.meetingWidth
            if old.isHidden {
                resetInstant(width: target, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            } else {
                withAnimation(VeloraMotion.spring) {
                    width = target
                    height = HUDGeometry.height
                    showCheck = false
                }
            }

        case .inserted:
            // Same self-healing rule as .transcribing: entered from a
            // non-session state, the capsule must become visible again
            // before it shrinks into the checkmark circle.
            if old != .listening && old != .transcribing {
                let size = desiredListeningSize
                resetInstant(width: size.width, height: size.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }
            flashGreen = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard case .inserted = model.state else { return }
                withAnimation(VeloraMotion.springSlow) {
                    width = HUDGeometry.insertedDiameter
                    height = HUDGeometry.height
                    showCheck = true
                }
            }

        case .error, .meetingFailure:
            if old.isHidden {
                resetInstant(width: errorCapsuleWidth, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            } else {
                withAnimation(VeloraMotion.spring) {
                    width = errorCapsuleWidth
                    height = HUDGeometry.height
                    showCheck = false
                }
            }

        case .learned:
            if old == .standby {
                withAnimation(VeloraMotion.spring) {
                    width = learnedWidth
                    height = HUDGeometry.height
                }
            } else {
                resetInstant(width: learnedWidth, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .notice:
            if case .notice = old {
                // Same surface, new text (meeting progress ticks every few
                // seconds). A full exit/enter reset here blanked the capsule
                // on every update; resize in place instead.
                withAnimation(VeloraMotion.spring) {
                    width = noticeWidth
                }
            } else if old == .standby {
                withAnimation(VeloraMotion.spring) {
                    width = noticeWidth
                    height = HUDGeometry.height
                }
            } else {
                resetInstant(width: noticeWidth, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .ruleOffer:
            let target = liveMetrics(for: new).size
            if old == .standby {
                withAnimation(VeloraMotion.spring) {
                    width = target.width
                    height = HUDGeometry.height
                }
            } else {
                resetInstant(width: target.width, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .actionResult:
            if case .actionResult = old {
                withAnimation(VeloraMotion.spring) {
                    width = actionResultWidth
                }
            } else if old == .standby {
                withAnimation(VeloraMotion.spring) {
                    width = actionResultWidth
                    height = HUDGeometry.height
                }
            } else {
                resetInstant(width: actionResultWidth, height: HUDGeometry.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .diff:
            // A visible pill or an earlier diff grows in place; anything
            // else fades the card in at its final size.
            let size = Self.capsuleMetrics(for: new, context: nil).size
            let growsInPlace: Bool = {
                if case .diff = old { return true }
                return old == .standby
            }()
            if growsInPlace {
                withAnimation(VeloraMotion.spring) {
                    width = size.width
                    height = size.height
                }
            } else {
                resetInstant(width: size.width, height: size.height)
                withAnimation(VeloraMotion.spring) {
                    opacity = 1
                    scale = 1
                    yOffset = 0
                }
            }

        case .hidden(let style):
            switch style {
            case .success:
                withAnimation(VeloraMotion.standard) {
                    opacity = 0
                    scale = 0.85
                }
            case .cancel:
                withAnimation(VeloraMotion.quick) {
                    opacity = 0
                    scale = 0.9
                    yOffset = 8
                }
            }
        }
    }

    private func resetInstant(width targetWidth: CGFloat, height targetHeight: CGFloat) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            width = targetWidth
            height = targetHeight
            opacity = 0
            scale = 0.8
            yOffset = 12
            showCheck = false
            flashGreen = false
        }
    }
}

/// Keeps visible word identities across surface edits, while a stockpile of
/// appended confirmed words locks into primary ink one word at a time.
struct LiveTranscriptPacer {
    private(set) var words: [String] = []
    private(set) var visibleCount = 0

    static func wordKey(_ word: String) -> String {
        let lowered = word.lowercased()
        let key = lowered.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
        return key.isEmpty ? lowered : key
    }

    var pendingCount: Int { words.count - visibleCount }
    var delay: TimeInterval { pendingCount > 5 ? 0.02 : 0.04 }
    var visibleText: String { words.prefix(visibleCount).joined(separator: " ") }
    var pendingText: String { words.dropFirst(visibleCount).joined(separator: " ") }

    mutating func update(_ text: String, flush: Bool) {
        let updated = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if flush {
            visibleCount = updated.count
        } else if !words.isEmpty {
            let oldKeys = words.map(Self.wordKey)
            let newKeys = updated.map(Self.wordKey)
            // CollectionDifference aligns word identities rather than bytes.
            // Re-casing/punctuation updates keep their revealed positions;
            // contractions inside a revealed prefix retain the following words.
            let diff = newKeys.difference(from: oldKeys)
            var removed = Set<Int>()
            var inserted = Set<Int>()
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            let oldMatches = oldKeys.indices.filter { !removed.contains($0) }
            let newMatches = newKeys.indices.filter { !inserted.contains($0) }
            var boundary = 0
            var lastMatchedOld: Int?
            for (old, new) in zip(oldMatches, newMatches) where old < visibleCount {
                boundary = new + 1
                lastMatchedOld = old
            }
            // A corrected trailing word still occupies an already shown slot.
            if lastMatchedOld != visibleCount - 1 && !removed.isEmpty {
                boundary = min(visibleCount, updated.count)
            }
            visibleCount = min(boundary, updated.count)
        }
        words = updated
    }

    mutating func advance() {
        visibleCount = min(words.count, visibleCount + 1)
    }
}

private struct LiveStreamingTranscriptView: View {
    let confirmed: String
    let tentative: String
    let placeholder: String
    let isListening: Bool
    let primaryColor: Color
    let secondaryColor: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pacer = LiveTranscriptPacer()

    private struct Input: Equatable {
        let confirmed: String
        let flush: Bool
    }

    private var text: String {
        [confirmed, tentative].filter { !$0.isEmpty }.joined(separator: " ")
    }

    var body: some View {
        Group {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(secondaryColor)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                let isMultiLineScroll = text.count > 75
                displayText
                    .font(.system(size: 14, weight: .medium))
                    .lineSpacing(3)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(isMultiLineScroll ? 0.50 : 1.0), location: 0.0),
                                .init(color: .white, location: 0.24),
                                .init(color: .white, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom)
                    )
            }
        }
        .onAppear {
            // Preserve existing snapshot/initial-value rendering.
            pacer.update(confirmed, flush: true)
        }
        .task(id: Input(confirmed: confirmed, flush: reduceMotion || !isListening)) {
            pacer.update(confirmed, flush: reduceMotion || !isListening)
            while pacer.pendingCount > 0 {
                do {
                    try await Task.sleep(for: .seconds(pacer.delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                pacer.advance()
            }
        }
    }

    private var displayText: Text {
        let secondary = [pacer.pendingText, tentative].filter { !$0.isEmpty }.joined(separator: " ")
        let separator = pacer.visibleText.isEmpty || secondary.isEmpty ? "" : " "
        return Text(pacer.visibleText).foregroundColor(primaryColor)
            + Text(separator + secondary).foregroundColor(secondaryColor.opacity(0.68))
            + liveTrailingDot
    }

    private var liveTrailingDot: Text {
        guard isListening else { return Text("") }
        return Text(" ●")
            .font(.system(size: 7, weight: .bold))
            .foregroundColor(VeloraBrand.sky.color)
    }
}

/// One step of the HUD chip's morph (`HUDView.chipTransition`): blur,
/// vertical drift and opacity together.
private struct HUDChipMorph: ViewModifier {
    let blur: CGFloat
    let offset: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .blur(radius: blur)
            .offset(y: offset)
            .opacity(opacity)
    }
}
