// Liquid Glass theme for 1Shot.
//
// How it works
// - On macOS 26 and later we use Apple's own Liquid Glass. The system draws it on the GPU, so it
//   bends and tints whatever is behind the window without us capturing the screen or running timers.
// - On macOS 13 to 15 that material doesn't exist, so the app keeps its original window and controls.
//
// Rules that keep it fast and readable
// - Glass is for controls and panes only. List rows are never glass, so scrolling stays cheap.
// - Pieces that sit side by side share one GlassEffectContainer, so they are drawn in one pass.
// - Glass can't sample other glass, so panes sit next to each other instead of being nested.
//
// Accessibility: the system makes its glass more opaque for Reduce Transparency and Increase
// Contrast. Reduce Motion is handled where the menu opens (see GlassActionMenu).
import AppKit
import SwiftUI

enum LiquidGlass {
    /// True when the system provides real Liquid Glass.
    static var isSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
    /// Gap between panes. It must stay larger than `mergeDistance`, or resting panes flow together.
    static let gap: CGFloat = 10
    /// Panes closer than this blend like droplets.
    static let mergeDistance: CGFloat = 6
    /// Clear space around the glass, so its shadow isn't cut off at the window edge.
    static let margin: CGFloat = 24
    static let paneRadius: CGFloat = 24
    static let controlSize: CGFloat = 48

    /// Makes the window itself invisible, so the glass samples the desktop and not a grey backdrop.
    static func prepare(_ panel: NSPanel) {
        guard isSupported else { return }      // older systems keep the original window
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false                // each piece of glass casts its own shadow
        // Without a visible title bar, its buttons would float over empty space. Esc still closes.
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
    }
}

extension View {
    /// Places a view on a pane of glass. Does nothing before macOS 26.
    @ViewBuilder func glassPane<S: Shape>(in shape: S) -> some View {
        if #available(macOS 26.0, *) { glassEffect(.regular, in: shape) } else { self }
    }

    /// Look of a folder button: a glass capsule, tinted when selected.
    @ViewBuilder func folderChip(selected: Bool) -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(GlassChipStyle(selected: selected))
        } else {
            buttonStyle(.bordered).tint(selected ? .accentColor : .gray)
        }
    }

    /// Lets the user move the window by dragging this view, since the glass window has no title bar.
    @ViewBuilder func dragsGlassWindow() -> some View {
        if #available(macOS 26.0, *) { gesture(WindowDragGesture()) } else { self }
    }

    /// Lets glass shadows spill outside a scroll view instead of being cut off.
    @ViewBuilder func unclippedGlass() -> some View {
        if #available(macOS 26.0, *) { scrollClipDisabled() } else { self }
    }

    /// Cuts off what sticks out at the sides, but leaves room above and below for glass shadows.
    /// Without this, the folder buttons of a narrow list would run over the preview.
    func clippedSideways() -> some View {
        padding(.vertical, LiquidGlass.gap).clipped().padding(.vertical, -LiquidGlass.gap)
    }
}

/// Groups neighbouring glass so it is drawn together. Passes content through on older systems.
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: LiquidGlass.mergeDistance) { content }
        } else {
            content
        }
    }
}

@available(macOS 26.0, *)
struct GlassChipStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.controlActiveState) private var windowState
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .lineLimit(1)
            // The system fades the tint in inactive windows, where white text would be unreadable
            .foregroundStyle(selected && windowState != .inactive ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .contentShape(Capsule())
            // .interactive() makes the glass flex and light up under the pointer
            .glassEffect(.regular.tint(selected ? .accentColor : nil).interactive(), in: Capsule())
    }
}

/// A full-width menu row that highlights under the pointer.
struct GlassMenuItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.primary.opacity(configuration.isPressed ? 0.2 : hovering ? 0.1 : 0),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// A round button that morphs into a menu.
/// Both states share one glass ID, so the system stretches a single piece of glass between them.
/// Larger glass is drawn thicker, with stronger bending; we add a deeper shadow while it is open.
@available(macOS 26.0, *)
struct GlassActionMenu<Items: View>: View {
    @Binding var isOpen: Bool
    let isEnabled: Bool
    var width: CGFloat = 210
    @ViewBuilder var items: Items
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: LiquidGlass.mergeDistance) {
            if isOpen {
                VStack(alignment: .leading, spacing: 0) { items }
                    .buttonStyle(GlassMenuItemStyle())
                    .padding(8)
                    .frame(width: width)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
                    .glassEffectID("actions", in: glass)
            } else {
                Button { isOpen = true } label: {
                    Image(systemName: "ellipsis").font(.title2)
                        .frame(width: LiquidGlass.controlSize, height: LiquidGlass.controlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
                .accessibilityLabel("Screenshot actions")
                .help("Actions for the selected screenshot")
                .glassEffect(.regular.interactive(isEnabled), in: Circle())
                .glassEffectID("actions", in: glass)
            }
        }
        .shadow(color: .black.opacity(isOpen ? 0.3 : 0), radius: isOpen ? 22 : 0, y: isOpen ? 12 : 0)
        // Reduce Motion: switch instantly instead of morphing
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8), value: isOpen)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8), value: width)
    }
}

/// Gives the surrounding scroll view thin overlay scroll bars. The "always show" style from System
/// Settings paints a solid white track, which would cut through the glass.
struct OverlayScrollBars: NSViewRepresentable {
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) { view.apply() }

    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }
        func apply() {
            guard LiquidGlass.isSupported, let scroll = enclosingScrollView,
                  scroll.scrollerStyle != .overlay else { return }
            scroll.scrollerStyle = .overlay
        }
    }
}
