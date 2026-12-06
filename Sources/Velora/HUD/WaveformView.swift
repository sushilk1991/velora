import SwiftUI

/// Original 24-bar waveform: 12 spectrum bands mirrored center-out in one
/// Canvas at native display refresh (60–120Hz ProMotion). Pauses completely
/// when hidden or idle so zero frames are rendered off-screen.
struct WaveformView: View {
    let levels: WaveformLevelStore
    /// True in the transcribing state: bars settle to 4 pt + shimmer sweep.
    let settle: Bool
    /// Success flash: bars tint green for 150 ms before the circle morph.
    let flashGreen: Bool
    /// Hidden HUDs stay mounted for smooth morphs; pause invisible redraws.
    let active: Bool

    static let strip = HUDGeometry.waveformSize

    var body: some View {
        TimelineView(.animation(paused: !active)) { timeline in
            Canvas { context, size in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let heights = levels.displayHeights(settle: settle, time: time)

                var shimmerCenter: CGFloat = -1000
                if settle {
                    let phase = (time / 1.15).truncatingRemainder(dividingBy: 1.0)
                    let eased = phase < 0.5
                        ? 2 * phase * phase
                        : 1 - pow(-2 * phase + 2, 2) / 2
                    shimmerCenter = -30 + CGFloat(eased) * (size.width + 60)
                }

                for index in 0..<WaveformLevelStore.barCount {
                    let centerDistance = index < WaveformLevelStore.halfCount
                        ? WaveformLevelStore.halfCount - 1 - index
                        : index - WaveformLevelStore.halfCount
                    let x = CGFloat(index) * 5
                    let barHeight = min(max(heights[centerDistance], 2.5), size.height)
                    let rect = CGRect(
                        x: x,
                        y: (size.height - barHeight) / 2,
                        width: 3,
                        height: barHeight)

                    let normalized = Double(min(1, max(0, (barHeight - 3) / max(1, size.height - 3))))
                    var opacity = settle ? 0.45 : (0.42 + 0.58 * normalized)
                    if settle {
                        let distance = (x + 1.5 - shimmerCenter) / 28
                        let boost = exp(-distance * distance * 2)
                        opacity = min(1, 0.42 + boost * 0.58)
                    }

                    let color: Color = flashGreen
                        ? VeloraStatus.success
                        : VeloraBrand.barColor(
                            fraction: Double(index) / Double(WaveformLevelStore.barCount - 1),
                            darkMode: true)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: 1.5),
                        with: .color(color.opacity(opacity)))
                }
            }
        }
        .frame(width: Self.strip.width, height: Self.strip.height)
    }
}

/// Smooth 12-bar adaptive waveform for the Live View Card, replacing the tiny
/// 4-stick indicator with fluid 120Hz frequency-shaped bars.
struct CompactLiveWaveformView: View {
    let levels: WaveformLevelStore
    let active: Bool
    let settling: Bool

    private static let barCount = 12
    private static let stripSize = CGSize(width: 58, height: 24)

    var body: some View {
        TimelineView(.animation(paused: !active && !settling)) { timeline in
            Canvas { context, size in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let heights = levels.displayHeights(settle: settling || !active, time: time)
                let barW: CGFloat = 2.6
                let gap: CGFloat = 2.4
                let totalW = CGFloat(Self.barCount) * barW + CGFloat(Self.barCount - 1) * gap
                let startX = (size.width - totalW) / 2

                for i in 0..<Self.barCount {
                    let half = Self.barCount / 2
                    let dist = i < half ? (half - 1 - i) : (i - half)
                    let sampleIdx = min(heights.count - 1, dist * 2)
                    let raw = heights[sampleIdx]
                    let normalized = min(1, max(0, (raw - 4) / max(1, HUDGeometry.waveformSize.height - 4)))
                    let bh = max(3.5, 3.5 + normalized * (size.height - 5))
                    let x = startX + CGFloat(i) * (barW + gap)
                    let rect = CGRect(x: x, y: (size.height - bh) / 2, width: barW, height: bh)
                    let alpha = settling ? 0.45 : (0.40 + 0.60 * Double(normalized))
                    let color = VeloraBrand.barColor(
                        fraction: Double(i) / Double(Self.barCount - 1),
                        darkMode: true)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: barW / 2),
                        with: .color(color.opacity(alpha)))
                }
            }
        }
        .frame(width: Self.stripSize.width, height: Self.stripSize.height)
        .accessibilityHidden(true)
    }
}

/// Dual-channel meeting waveform (warm coral for your mic, cool sky-cyan for
/// Mac/remote audio) rendered at native display refresh inside the meeting pill.
struct MeetingDualWaveformView: View {
    let levels: WaveformLevelStore
    let active: Bool
    let showsSystem: Bool

    var body: some View {
        TimelineView(.animation(paused: !active)) { timeline in
            Canvas { context, size in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let bars = levels.displayMeetingBars(time: time, maxHeight: size.height - 2)
                let count = WaveformLevelStore.meetingBarCount
                let barW: CGFloat = 2.5
                let gap: CGFloat = 2.2
                let totalW = CGFloat(count) * barW + CGFloat(count - 1) * gap
                let startX = (size.width - totalW) / 2

                for i in 0..<count {
                    let x = startX + CGFloat(i) * (barW + gap)
                    if showsSystem {
                        let sh = bars.system[i]
                        let sNorm = Double(min(1, max(0, (sh - 3) / max(1, size.height - 5))))
                        let sRect = CGRect(x: x, y: (size.height - sh) / 2, width: barW, height: sh)
                        context.fill(
                            Path(roundedRect: sRect, cornerRadius: barW / 2),
                            with: .color(HUDPalette.meetingSystem.opacity(0.38 + 0.62 * sNorm)))
                    }
                    let mh = bars.mic[i]
                    let mNorm = Double(min(1, max(0, (mh - 3) / max(1, size.height - 5))))
                    if !showsSystem || mh > 3.6 {
                        let mRect = CGRect(x: x, y: (size.height - mh) / 2, width: barW, height: mh)
                        context.fill(
                            Path(roundedRect: mRect, cornerRadius: barW / 2),
                            with: .color(HUDPalette.meetingMic.opacity(0.42 + 0.58 * mNorm)))
                    }
                }
            }
        }
        .frame(width: 38, height: 20)
        .accessibilityHidden(true)
    }
}

/// Flowing bottom-edge Aurora ribbons + orbiting perimeter highlight shown
/// while finalizing/transcribing. GPU-composited and completely paused when off.
struct HUDAuroraOverlay: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: !active || reduceMotion)) { timeline in
            Canvas { context, size in
                let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                let blobs: [(CGFloat, CGFloat, CGFloat, Color)] = [
                    (size.width * (0.28 + 0.16 * CGFloat(sin(t * 1.15))),
                     size.height * 0.96, size.width * 0.44, HUDPalette.auroraInner),
                    (size.width * (0.54 + 0.20 * CGFloat(cos(t * 0.88))),
                     size.height * 1.0, size.width * 0.46, HUDPalette.auroraMid),
                    (size.width * (0.76 + 0.14 * CGFloat(sin(t * 1.35 + 1.1))),
                     size.height * 0.92, size.width * 0.36, HUDPalette.auroraOuter),
                ]
                context.blendMode = .screen
                for (cx, cy, radius, color) in blobs {
                    let center = CGPoint(x: cx, y: cy)
                    let gradient = Gradient(colors: [
                        color.opacity(0.30),
                        color.opacity(0.10),
                        .clear,
                    ])
                    context.fill(
                        Path(CGRect(origin: .zero, size: size)),
                        with: .radialGradient(
                            gradient,
                            center: center,
                            startRadius: 0,
                            endRadius: max(20, radius)))
                }
            }
        }
        .opacity(active ? 1 : 0)
        .animation(VeloraMotion.standard, value: active)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
