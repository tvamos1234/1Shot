// Zooming and moving the image in the preview with the trackpad.
//
//     Pinch                          zooms in and out, around the pointer
//     Slide two fingers              moves the image in any direction, once it is zoomed in
//     Double-tap with two fingers    zooms in to real size, or back out to the whole image
//
// How it works
// - It is an NSScrollView, which has pinching and momentum built in. That makes it feel
//   the same as in other Mac apps, and there are no gestures to recognise here.
// - A magnification of 1 always means "the whole image fits in the pane", whatever the size of the pane.
// - Dragging with the button pressed still moves the window (see WindowDragging.swift).
// - macOS only sends pinches to the active app, so 1Shot becomes active while the pointer is on the image
//   (see activateForGestures in WindowDragging.swift).
//
// What keeps it fast
// - The image is the contents of a layer, so the GPU scales and moves it. Nothing is drawn again or laid out
//   by SwiftUI during a gesture.
// - `onZoom` is only called when a gesture has ended, so a sharper image is loaded once, not on every movement.
import AppKit
import SwiftUI

struct ZoomableImage: NSViewRepresentable {
    /// Its size must be one point per pixel of the original file (see PreviewLoader).
    let image: NSImage
    /// Pixels per point of the display.
    let displayScale: CGFloat
    let label: String
    /// Called after zooming, with the new magnification.
    let onZoom: (CGFloat) -> Void

    func makeNSView(context: Context) -> ZoomScrollView { ZoomScrollView() }
    func updateNSView(_ view: ZoomScrollView, context: Context) {
        view.onZoom = onZoom
        view.show(image, displayScale: displayScale, label: label)
    }
}

final class ZoomScrollView: NSScrollView {
    private static let cornerRadius: CGFloat = 8
    /// How many screen pixels one image pixel may cover at most. Beyond this there is nothing more to see.
    private static let largestPixel: CGFloat = 4

    var onZoom: ((CGFloat) -> Void)?
    private let imageView = ImageLayerView()
    private var image: NSImage?
    private var displayScale: CGFloat = 1
    /// Magnification at which one image pixel is one screen pixel. Never below 1, because small screenshots
    /// aren't enlarged to fill the pane.
    private var realSize: CGFloat = 1

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
        documentView = imageView
        drawsBackground = false                  // the glass or the window shows through around the image
        contentView.drawsBackground = false
        automaticallyAdjustsContentInsets = false
        hasHorizontalScroller = false
        hasVerticalScroller = false
        usesPredominantAxisScrolling = false     // otherwise the image can't be moved diagonally
        // Stop exactly at the edges of the image. Bouncing would pull it past the edge and back on every push,
        // which makes it jitter when the user keeps sliding there.
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        allowsMagnification = true
        minMagnification = 1
        // A zoomed image fills the pane; round its corners like those of an image that fits
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // Removed automatically along with this view
        NotificationCenter.default.addObserver(self, selector: #selector(pinchEnded),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }
    required init?(coder: NSCoder) { fatalError("ZoomScrollView is only created in code") }

    /// Shows an image. Replacing it with a sharper version of the same one keeps the zoom and the position.
    func show(_ image: NSImage, displayScale: CGFloat, label: String) {
        imageView.setAccessibilityLabel(label)
        // SwiftUI also calls this when nothing relevant changed
        guard image !== self.image || displayScale != self.displayScale else { return }
        if image !== self.image {
            self.image = image
            imageView.show(image)
        }
        self.displayScale = displayScale
        fitImage(around: visibleMiddle)
    }

    /// The pane was resized.
    override func setFrameSize(_ size: NSSize) {
        let middle = visibleMiddle      // before the system moves the visible part along with the new size
        super.setFrameSize(size)
        fitImage(around: middle)
    }

    /// The spot of the image in the middle of the pane, as a fraction of its size. nil before the first layout.
    private var visibleMiddle: CGPoint? {
        let size = imageView.frame.size, visible = contentView.bounds
        guard size.width > 0, size.height > 0 else { return nil }
        return CGPoint(x: visible.midX / size.width, y: visible.midY / size.height)
    }

    /// Gives the image the size at which it fits in the pane. If it is zoomed in, `middle` is kept in the middle.
    private func fitImage(around middle: CGPoint?) {
        // Before the first layout the pane has no size yet, and a broken image may not have one at all
        guard let image, image.size.width > 0, image.size.height > 0, displayScale > 0,
              frame.width > 0, frame.height > 0 else { return }
        // Small screenshots stay at their real size instead of being blown up and blurry
        let scale = min(frame.width / image.size.width, frame.height / image.size.height, 1 / displayScale)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        realSize = max(1 / displayScale / scale, 1)
        maxMagnification = realSize * Self.largestPixel

        let old = imageView.frame.size
        // A sharper version can differ by a fraction of a point, due to rounding. Ignoring that keeps the image
        // from shifting, even if the next gesture has already begun.
        let isSameSize = abs(old.width - size.width) < 0.5 && abs(old.height - size.height) < 0.5
        if !isSameSize { imageView.setFrameSize(size) }
        // In a larger pane the image itself is larger too, so the limit may now be lower than the current zoom
        if magnification > maxMagnification { magnification = maxMagnification }

        var target = contentView.bounds
        if let middle, !isSameSize {
            target.origin = CGPoint(x: middle.x * size.width - target.width / 2, y: middle.y * size.height - target.height / 2)
        }
        // Also needed if only the pane changed, to center the image again and not leave a gap next to it
        contentView.scroll(to: contentView.constrainBoundsRect(target).origin)
        reflectScrolledClipView(contentView)
    }

    /// Called by the system for every movement and zoom step.
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        // The image's layer is magnified including its corners. This keeps them equally round on the screen.
        imageView.setCornerRadius(Self.cornerRadius / max(magnification, 0.01))
    }

    // MARK: Receiving pinches

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        // .activeAlways: the point is to notice the pointer while 1Shot isn't active yet
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    private var hoverArea: NSTrackingArea?

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        (window as? DragAnywherePanel)?.activateForGestures()
    }
    // Don't override scrollWheel here: AppKit then falls back to an older way of scrolling, and moving the image
    // no longer works properly. DragAnywherePanel watches for scrolling instead.

    // MARK: Zooming

    @objc private func pinchEnded() { onZoom?(magnification) }

    /// Double-tap with two fingers. Zooms in on the spot under the pointer.
    override func smartMagnify(with event: NSEvent) {
        guard image != nil else { return }
        // If real size is hardly larger than what is shown already, zoom in by a useful amount instead
        let target = magnification > 1.01 ? 1 : max(realSize, 2)
        let point = contentView.convert(event.locationInWindow, from: nil)
        NSAnimationContext.runAnimationGroup({ _ in
            animator().setMagnification(target, centeredAt: point)
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.onZoom?(self.magnification)
        })
    }
}

/// Keeps the image in the middle while it is smaller than the pane. The system would put it in a corner.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var result = super.constrainBoundsRect(proposed)
        guard let image = documentView?.frame else { return result }
        // Per direction: a wide image can already fill the width while there is still room above and below
        if result.width >= image.width { result.origin.x = image.midX - result.width / 2 }
        if result.height >= image.height { result.origin.y = image.midY - result.height / 2 }
        return result
    }
}

/// Shows an image as the contents of its layer.
private final class ImageLayerView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never       // the contents are set below, never drawn
        layer?.contentsGravity = .resize         // the view already has the right proportions
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError("ImageLayerView is only created in code") }

    func show(_ image: NSImage) {
        // The decoded image as it is, without making a copy
        let contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        withoutAnimation { layer?.contents = contents }
    }
    func setCornerRadius(_ radius: CGFloat) {
        guard layer?.cornerRadius != radius else { return }
        withoutAnimation { layer?.cornerRadius = radius }
    }
    /// Layers fade or glide to a new value by default, which would lag behind the fingers.
    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
