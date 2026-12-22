import AppKit
import SwiftUI

// Velora's glass. Three layers, always in this order:
//
//     ┌ rim ──────── specular top edge fading down, whisper hairline
//     ├ tint ─────── calibrated translucent paper or ink; holds text contrast
//     └ material ─── live macOS vibrancy, sampling what is behind the window
//
// The tint is what makes it safe to read: each is thick enough that body
// text clears 4.5:1 whatever sits behind (docs/DESIGN.md §3). A window
// parked off-display (`--window-snapshot`) has no wallpaper to sample, so
// the material draws its own flat tone there and the tint, rim and glow
// carry the look. Reduce Transparency swaps the first two for the solid
// canvas.

/// A live macOS material sampling what is behind the window. Never takes a
/// click: the window still drags by its background and controls above keep
/// their first click.
struct GlassMaterial: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    /// Rounds the material itself. A behind-window material is composited by
    /// the window server, so a SwiftUI clip does not cut it.
    var radius: CGFloat = 0
    var style = RoundedCornerStyle.continuous

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = PassiveMaterialView()
        view.blendingMode = .behindWindow
        // Glass stays glass when another app takes focus, as the HUD's does.
        view.state = .active
        view.material = material
        view.maskImage = radius > 0 ? Self.mask(radius: radius, style: style) : nil
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }

    /// A stretchable rounded rectangle: fixed corners, one point between.
    private static func mask(radius: CGFloat, style: RoundedCornerStyle) -> NSImage {
        // A continuous corner's curve runs about 1.53 radii along the edge.
        let cap = style == .continuous ? ceil(radius * 1.6) : radius
        let side = cap * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(.black)
            context.addPath(RoundedRectangle(cornerRadius: radius, style: style).path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        image.resizingMode = .stretch
        return image
    }
}

private final class PassiveMaterialView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The ground of every Velora window: material, tint, then sky and apricot
/// light falling across it. `MainWindowController.applyShellChrome` clears
/// the window behind it.
struct WindowBackdrop: View {
    /// The share of `WindowGlow` it carries. A working window takes enough
    /// to give the glass something to catch and too little to colour the
    /// content; a welcome or About window takes all of it.
    var glow = 0.38
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if reduceTransparency {
                VeloraPanel.canvas
            } else {
                GlassMaterial(material: .underWindowBackground)
                VeloraPanel.canvasTint
            }
            WindowGlow().opacity(glow)
        }
        .ignoresSafeArea()
    }
}

/// The rail's surface: a lighter sheet of glass floating over the backdrop,
/// more see-through than the canvas, lit along its top edge and lifted on a
/// soft shadow. macOS 26 adds its own Liquid Glass over the material.
struct SidebarSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeloraRadius.sidebar, style: .continuous)
    }

    func body(content: Content) -> some View {
        // The tint sits on top of Liquid Glass: under it, the glass greys it.
        liquid(content.background(Self.shape.fill(VeloraPanel.sidebar)))
            .background {
                ZStack {
                    // Casts the shadow and stands in for the material where
                    // there is none.
                    Self.shape.fill(VeloraPanel.canvas)
                        .shadow(color: Color(nsColor: VeloraPanel.railShadowColor), radius: 18, y: 8)
                        .shadow(color: Color(nsColor: VeloraPanel.railShadowColor), radius: 3, y: 1)
                    if !reduceTransparency {
                        GlassMaterial(material: .sidebar, radius: VeloraRadius.sidebar)
                    }
                }
            }
            .overlay(GlassRim(radius: VeloraRadius.sidebar))
    }

    @ViewBuilder private func liquid(_ content: some View) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular, in: Self.shape)
        } else {
            content.overlay(Self.shape.strokeBorder(VeloraPanel.hairline, lineWidth: 1).allowsHitTesting(false))
        }
    }
}

/// The light a pane of glass catches: bright along the top edge, gone by the
/// middle, a trace returning at the foot. Sits just inside the hairline.
struct GlassRim: View {
    let radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: max(radius - 1, 0), style: .continuous)
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: Color(nsColor: VeloraPanel.rimColor), location: 0),
                        .init(color: Color(nsColor: VeloraPanel.rimColor).opacity(0), location: 0.45),
                        .init(color: Color(nsColor: VeloraPanel.rimColor).opacity(0.14), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
            .padding(1)
            .allowsHitTesting(false)
    }
}

/// A pane's scroll view. It reaches the window's bottom and trailing edges,
/// so content slides out of sight instead of being cut by a line inside the
/// window, and it dissolves under the pane header. Content still rests on
/// the detail column's margins. Overlay scrollers, whatever the system
/// setting: a legacy track would narrow the cards by 15 pt.
///
///     header
///     ░░░░░░░░░░░  fades in over `fade`
///     ┌ card ┐  │  margins, inside the scroll view
///     └──────┘  │
///     ═══ window edge
struct PaneScroll<Content: View>: View {
    /// Room between the content and the scroll view's trailing edge.
    var trailing = WindowShellMetrics.detailTrailing
    @ViewBuilder var content: Content

    private static var fade: CGFloat { 16 }
    /// Room on the leading side for a card's shadow and focus ring.
    private static var bleed: CGFloat { 20 }

    var body: some View {
        ScrollView(.vertical) {
            content
                // Padding, not content margins: a margin here is a sideways
                // inset, which a scroll to x = 0 takes away.
                .padding(.leading, Self.bleed)
                .padding(.trailing, trailing)
                .background(OverlayScrollStyle())
        }
        .contentMargins(.top, Self.fade, for: .scrollContent)
        .contentMargins(.bottom, WindowShellMetrics.scrollFoot, for: .scrollContent)
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.fade)
                Color.black
            }
        }
        .padding(.top, -Self.fade)
        .padding(.leading, -Self.bleed)
        .padding(.trailing, -trailing)
    }
}
