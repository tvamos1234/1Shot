// Resizing of the two panes: the screenshot list and the preview.
//
// How it works
// - Each pane has its own width and height (PaneSizes). The window is always exactly large enough for
//   both, so the panes can never overlap each other or be cut off by the window.
// - The system's resize edges are not used: they only know the window as a whole, and with Liquid Glass
//   the window's edge is invisible and lies well outside the panes. Instead, ResizeOverlay lies on top of
//   the interface and only reacts along the edges of the panes. Everything else falls through.
// - All the arithmetic is in PaneGeometry, which has no state and touches no views.
//
// What keeps it fast
// - Only the small PaneFrame modifiers observe the sizes. While dragging, the list is laid out again,
//   but it isn't filtered or rebuilt.
// - Sizes are whole points, and a mouse movement that changes nothing is ignored.
//
// Before macOS 26 both panes share one ordinary window. They then have separate widths but the same
// height, as a shorter pane would only leave an empty area in the window.
import AppKit
import Combine
import SwiftUI

enum Pane { case list, preview }

/// The sides of a pane that are being dragged. A corner is two sides at once.
struct ResizeEdges: OptionSet, Hashable {
    let rawValue: Int
    static let left = ResizeEdges(rawValue: 1)
    static let right = ResizeEdges(rawValue: 2)
    static let top = ResizeEdges(rawValue: 4)
    static let bottom = ResizeEdges(rawValue: 8)
}

/// Current size of each pane. Kept apart from `Store`, so that resizing doesn't redraw everything.
final class PaneSizes: ObservableObject {
    struct Value: Equatable {
        var list: CGSize
        var preview: CGSize
        subscript(pane: Pane) -> CGSize {
            get { pane == .list ? list : preview }
            set { if pane == .list { list = newValue } else { preview = newValue } }
        }
    }
    /// One value for both panes, so a change to both causes a single update.
    @Published var value = Value(list: CGSize(width: 592, height: 432),
                                 preview: CGSize(width: PreviewLayout.idealWidth, height: 432))
    /// The preview width the user chose. nil until then: it then opens at its ideal width, or narrower
    /// if there is little room next to the list.
    var preferredPreviewWidth: CGFloat?
    /// nil until the user changes it: the preview then opens as tall as the list.
    var preferredPreviewHeight: CGFloat?

    // MARK: Remembering the sizes after quitting

    /// Names of the saved values in UserDefaults, the system's own settings storage for apps.
    private enum Key {
        static let listWidth = "listWidth", listHeight = "listHeight"
        static let previewWidth = "previewWidth", previewHeight = "previewHeight"
    }

    /// Restores what was saved. Anything missing or invalid keeps its default. Sizes too large for the
    /// current screen are limited when the panel is shown, as the screen may differ from last time.
    init() {
        func saved(_ key: String, atLeast smallest: CGFloat) -> CGFloat? {
            guard let number = UserDefaults.standard.object(forKey: key) as? Double, number.isFinite else { return nil }
            return max(CGFloat(number).rounded(), smallest)
        }
        let list = PaneGeometry.minSize(.list), preview = PaneGeometry.minSize(.preview)
        if let width = saved(Key.listWidth, atLeast: list.width) { value.list.width = width }
        if let height = saved(Key.listHeight, atLeast: list.height) { value.list.height = height }
        if let width = saved(Key.previewWidth, atLeast: preview.width) { preferredPreviewWidth = width }
        preferredPreviewHeight = saved(Key.previewHeight, atLeast: preview.height)
    }

    /// Saves the result of a drag. Called once at its end, not on every mouse movement.
    /// Only the dragged direction is saved: the other one may have been limited by the screen, not chosen.
    func save(_ pane: Pane, _ edges: ResizeEdges) {
        let defaults = UserDefaults.standard, size = value[pane]
        if !edges.isDisjoint(with: [.left, .right]) {
            defaults.set(Double(size.width), forKey: pane == .list ? Key.listWidth : Key.previewWidth)
        }
        if !edges.isDisjoint(with: [.top, .bottom]) {
            // Without glass both panes share one height, which is the list's
            let isList = pane == .list || !LiquidGlass.isSupported
            defaults.set(Double(size.height), forKey: isList ? Key.listHeight : Key.previewHeight)
        }
    }
}

/// Pure calculations: given sizes and a drag, where does everything go?
enum PaneGeometry {
    /// Smallest useful size. The list still fits the search prompt, a row with its thumbnail and trash
    /// button, and the open actions menu. The preview still fits its title, close button and an image.
    static func minSize(_ pane: Pane) -> CGSize {
        switch pane {
        case .list: return CGSize(width: 360, height: 340)
        case .preview: return CGSize(width: PreviewLayout.minWidth, height: LiquidGlass.isSupported ? 200 : 340)
        }
    }

    /// Space between the window's edge and the panes. Without glass, the top also holds the title bar.
    static let insets = LiquidGlass.isSupported
        ? NSEdgeInsets(top: LiquidGlass.margin, left: LiquidGlass.margin, bottom: LiquidGlass.margin, right: LiquidGlass.margin)
        : NSEdgeInsets(top: 44, left: 16, bottom: 16, right: 16)
    /// How far the window may hang over the screen edge: the glass window's margin is invisible.
    static let overhang = LiquidGlass.isSupported ? LiquidGlass.margin : 0

    /// Height of the green bar above the panes. Fits one line of text, or two small ones.
    static let barHeight: CGFloat = 28
    /// What the window gains while the bar is shown. The panes themselves keep their size, so the bar never
    /// affects the sizes that are saved.
    static let barSpace = barHeight + LiquidGlass.gap

    /// Space between the top of the window and the panes.
    static func topInset(barOpen: Bool) -> CGFloat { insets.top + (barOpen ? barSpace : 0) }

    /// Total width of the visible panes.
    static func panesWidth(_ sizes: PaneSizes.Value, previewOpen: Bool) -> CGFloat {
        sizes.list.width + (previewOpen ? LiquidGlass.gap + sizes.preview.width : 0)
    }

    /// The window size that exactly fits the panes, and the bar if it is shown.
    static func windowSize(_ sizes: PaneSizes.Value, previewOpen: Bool, barOpen: Bool) -> CGSize {
        let height = previewOpen ? max(sizes.list.height, sizes.preview.height) : sizes.list.height
        return CGSize(width: panesWidth(sizes, previewOpen: previewOpen) + insets.left + insets.right,
                      height: height + topInset(barOpen: barOpen) + insets.bottom)
    }

    /// The area of each visible pane, measured from the top left of the window.
    static func paneRects(_ sizes: PaneSizes.Value, previewOpen: Bool, barOpen: Bool) -> [(pane: Pane, rect: CGRect)] {
        guard LiquidGlass.isSupported else {
            // One ordinary window: its own edges are the edges of the panes, which meet halfway the gap
            let window = CGRect(origin: .zero, size: windowSize(sizes, previewOpen: previewOpen, barOpen: barOpen))
            guard previewOpen else { return [(.list, window)] }
            let (list, preview) = window.divided(atDistance: insets.left + sizes.list.width + LiquidGlass.gap / 2, from: .minXEdge)
            return [(.list, list), (.preview, preview)]
        }
        let top = topInset(barOpen: barOpen)
        let list = CGRect(origin: CGPoint(x: insets.left, y: top), size: sizes.list)
        guard previewOpen else { return [(.list, list)] }
        let preview = CGRect(origin: CGPoint(x: list.maxX + LiquidGlass.gap, y: top), size: sizes.preview)
        return [(.list, list), (.preview, preview)]
    }

    /// Result of dragging `edges` of `pane` by `delta` (x to the right, y upwards, as on the screen).
    /// Always calculated from the start of the drag. Adding up small steps would let the edge drift away
    /// from the pointer once a limit has been hit.
    static func resize(_ start: PaneSizes.Value, window: CGRect, previewOpen: Bool, barOpen: Bool, pane: Pane,
                       edges: ResizeEdges, delta: CGVector, screen: CGRect) -> (sizes: PaneSizes.Value, window: CGRect) {
        let old = start[pane], smallest = minSize(pane)
        var new = old

        // Width. The other pane keeps its size and moves along, so the whole window grows or shrinks.
        if edges.contains(.left) {
            new.width = clamp(old.width - delta.dx, smallest.width, old.width,
                              room: window.minX - (screen.minX - overhang))
        } else if edges.contains(.right) {
            new.width = clamp(old.width + delta.dx, smallest.width, old.width,
                              room: screen.maxX + overhang - window.maxX)
        }

        // Height. The panes are aligned at the top.
        let lowest = screen.minY - overhang
        func bottom(_ size: CGSize) -> CGFloat { window.maxY - topInset(barOpen: barOpen) - insets.bottom - size.height }
        if edges.contains(.top) {
            new.height = clamp(old.height + delta.dy, smallest.height, old.height, room: screen.maxY - window.maxY)
            // Lowering the top also lowers the other pane; stop before that is pushed off the screen
            if previewOpen, LiquidGlass.isSupported {
                let other = start[pane == .list ? .preview : .list]
                new.height = max(new.height, old.height - max(bottom(other) - lowest, 0).rounded(.down))
            }
        } else if edges.contains(.bottom) {
            new.height = clamp(old.height - delta.dy, smallest.height, old.height, room: bottom(old) - lowest)
        }

        var sizes = start
        sizes[pane] = new
        if !LiquidGlass.isSupported { sizes.list.height = new.height; sizes.preview.height = new.height }

        // The side opposite the dragged one stays where it is
        let size = windowSize(sizes, previewOpen: previewOpen, barOpen: barOpen)
        let x = edges.contains(.left) ? window.maxX - size.width : window.minX
        let top = edges.contains(.top) ? window.maxY + new.height - old.height : window.maxY
        return (sizes, CGRect(x: x, y: top - size.height, width: size.width, height: size.height))
    }

    /// Keeps a length between its minimum and what fits on the screen. If the pane is already partly off
    /// the screen there is no room to grow, but it isn't forced to shrink either.
    private static func clamp(_ length: CGFloat, _ smallest: CGFloat, _ current: CGFloat, room: CGFloat) -> CGFloat {
        min(max(length.rounded(), smallest), max(current + max(room, 0).rounded(.down), smallest))
    }
}

/// Gives a pane its current size. Only this small modifier is updated while dragging.
struct PaneFrame: ViewModifier {
    @ObservedObject var sizes: PaneSizes
    let pane: Pane
    func body(content: Content) -> some View {
        let size = sizes.value[pane]
        // Without glass, the height simply follows the window (see the top of this file)
        content.frame(width: size.width, height: LiquidGlass.isSupported ? size.height : nil, alignment: .topLeading)
    }
}

/// Keeps the actions button above the list when the preview is attached on the right.
struct BesidePreview: ViewModifier {
    @ObservedObject var sizes: PaneSizes
    let previewOpen: Bool
    func body(content: Content) -> some View {
        content.padding(.trailing, previewOpen ? sizes.value.preview.width + LiquidGlass.gap : 0)
    }
}

/// Invisible layer above the interface that shows the resize pointers and handles the dragging.
final class ResizeOverlay: NSView {
    /// How far a handle reaches outside and inside a pane. Outside is half the gap, so that the handles of
    /// two neighbouring panes touch without overlapping. Inside stays clear of buttons and scroll bars.
    /// Without glass the panes already touch, so there is no outside.
    private static let outside = LiquidGlass.isSupported ? LiquidGlass.gap / 2 : 0
    private static let inside: CGFloat = 5
    /// Corners reach further in, because the rounded glass does too.
    private static let corner: CGFloat = 12

    private struct Drag {
        let pane: Pane
        let edges: ResizeEdges
        let mouse: CGPoint
        let sizes: PaneSizes.Value
        let window: CGRect
        var lastFrame: CGRect     // to notice when something else changes the window
    }
    private let store: Store
    private var drag: Drag?
    private var showsResizeCursor = false
    private var outlines: [CALayer] = []
    private var subscription: AnyCancellable?
    /// Called when a drag has ended, with the pane and the sides that were dragged.
    var onEnd: ((Pane, ResizeEdges) -> Void)?

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        guard LiquidGlass.isSupported else { return }
        // macOS sends clicks on fully transparent parts of a window to whatever is behind it. An outline too
        // faint to see makes the part of the handles outside the glass count as part of this window.
        // Layers are positioned by the GPU, so following the panes costs no drawing.
        wantsLayer = true
        for _ in 0..<2 {
            let outline = CALayer()
            outline.borderWidth = Self.outside
            outline.borderColor = NSColor.black.withAlphaComponent(0.01).cgColor
            outline.cornerRadius = LiquidGlass.paneRadius + Self.outside
            layer?.addSublayer(outline)
            outlines.append(outline)
        }
        subscription = store.panes.$value.combineLatest(store.$previewOpen, store.$barOpen).sink { [weak self] sizes, previewOpen, barOpen in
            self?.placeOutlines(PaneGeometry.paneRects(sizes, previewOpen: previewOpen, barOpen: barOpen).map(\.rect))
        }
    }
    private func placeOutlines(_ rects: [CGRect]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)      // follow at once instead of gliding
        for (i, outline) in outlines.enumerated() {
            outline.isHidden = i >= rects.count
            if i < rects.count { outline.frame = rects[i].insetBy(dx: -Self.outside, dy: -Self.outside) }
        }
        CATransaction.commit()
    }
    required init?(coder: NSCoder) { fatalError("ResizeOverlay is only created in code") }

    override var isFlipped: Bool { true }                       // measure from the top, like SwiftUI
    override var mouseDownCanMoveWindow: Bool { false }         // the top edge lies in the hidden title bar
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Which handle is at this point, if any.
    private func handle(at point: CGPoint) -> (pane: Pane, edges: ResizeEdges)? {
        for (pane, rect) in PaneGeometry.paneRects(store.panes.value, previewOpen: store.previewOpen, barOpen: store.barOpen) {
            guard rect.insetBy(dx: -Self.outside, dy: -Self.outside).contains(point) else { continue }
            func edges(within distance: CGFloat) -> (x: ResizeEdges, y: ResizeEdges) {
                (point.x < rect.minX + distance ? .left : point.x > rect.maxX - distance ? .right : [],
                 point.y < rect.minY + distance ? .top : point.y > rect.maxY - distance ? .bottom : [])
            }
            let corner = edges(within: Self.corner)
            if !corner.x.isEmpty, !corner.y.isEmpty { return (pane, corner.x.union(corner.y)) }
            let side = edges(within: Self.inside)
            let found = side.x.union(side.y)
            return found.isEmpty ? nil : (pane, found)
        }
        return nil
    }

    /// Only the handles catch the mouse; all other clicks go to the interface below.
    override func hitTest(_ point: NSPoint) -> NSView? {
        handle(at: convert(point, from: superview)) == nil ? nil : self
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // .activeAlways: the panel is used without 1Shot becoming the active app
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { updateCursor(event) }
    override func mouseMoved(with event: NSEvent) { updateCursor(event) }
    override func cursorUpdate(with event: NSEvent) { updateCursor(event) }
    override func mouseExited(with event: NSEvent) { if drag == nil { resetCursor() } }

    private func updateCursor(_ event: NSEvent) {
        if let drag { Self.cursor(for: drag.edges).set(); return }
        guard let found = handle(at: convert(event.locationInWindow, from: nil)) else { resetCursor(); return }
        Self.cursor(for: found.edges).set()
        showsResizeCursor = true
    }
    /// Only undoes our own pointer, so the text pointer of the search field is left alone.
    private func resetCursor() {
        if showsResizeCursor { NSCursor.arrow.set() }
        showsResizeCursor = false
    }
    private static func cursor(for edges: ResizeEdges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch edges {
            case [.top, .left]: position = .topLeft
            case [.top, .right]: position = .topRight
            case [.bottom, .left]: position = .bottomLeft
            case [.bottom, .right]: position = .bottomRight
            case .top: position = .top
            case .bottom: position = .bottom
            case .left: position = .left
            default: position = .right
            }
            return .frameResize(position: position, directions: .all)
        }
        // Older systems have no public diagonal pointer, so corners show the horizontal one
        return edges == .top || edges == .bottom ? .resizeUpDown : .resizeLeftRight
    }

    // MARK: Dragging

    /// Position on the screen at the time of the event, y upwards. Positions within the window can't be
    /// used, because the window itself moves when its left or top side is dragged.
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        guard let point = event.cgEvent?.location else { return NSEvent.mouseLocation }
        return CGPoint(x: point.x, y: -point.y)     // only differences are used, so the origin doesn't matter
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, let found = handle(at: convert(event.locationInWindow, from: nil)) else { return }
        store.menuOpen = false
        drag = Drag(pane: found.pane, edges: found.edges, mouse: screenPoint(event), sizes: store.panes.value,
                    window: window.frame, lastFrame: window.frame)
        Self.cursor(for: found.edges).set()
        showsResizeCursor = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let window, let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        // The preview was closed or the panel was hidden halfway, e.g. with Esc: the drag no longer applies
        guard window.frame == drag.lastFrame, window.isVisible else { self.drag = nil; resetCursor(); return }
        let mouse = screenPoint(event)
        let result = PaneGeometry.resize(drag.sizes, window: drag.window, previewOpen: store.previewOpen, barOpen: store.barOpen,
                                         pane: drag.pane, edges: drag.edges,
                                         delta: CGVector(dx: mouse.x - drag.mouse.x, dy: mouse.y - drag.mouse.y),
                                         screen: screen)
        guard result.sizes != store.panes.value else { return }
        // Both in the same pass, so the content and the window never disagree
        store.panes.value = result.sizes
        window.setFrame(result.window, display: true)
        self.drag?.lastFrame = window.frame
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        updateCursor(event)
        if store.panes.value != drag.sizes { onEnd?(drag.pane, drag.edges) }
    }
}
