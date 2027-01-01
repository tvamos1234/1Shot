// Moving the panel by dragging any part of the interface.
//
// How it works
// - DragAnywherePanel sees every mouse event before the interface does (sendEvent). A press that moves only a
//   few points is still a click. Once it moves further, the press is cancelled and the window moves instead.
// - Some parts already use dragging for something else. They keep that:
//     Resize handles, scroll bars    always do their own thing
//     Screenshot rows                drag at once: drags the file. Hold briefly, then drag: moves the window
//     Text fields with text in them  drag at once: selects text. Hold briefly, then drag: moves the window
//
// What keeps it fast
// - There are no timers or polling: whether a press was held follows from the time stamps of the events.
// - The system moves the window itself (performDrag), so nothing is laid out or drawn again. This also keeps
//   the usual behaviour at screen edges and between displays.
import AppKit
import SwiftUI

final class DragAnywherePanel: NSPanel {
    /// How far the pointer must move before a press is no longer a click.
    private static let threshold: CGFloat = 4
    /// How long to hold still on a row or text before dragging moves the window.
    private static let holdTime: TimeInterval = 0.4

    /// What a press landed on.
    private enum Target {
        case ordinary                   // buttons, labels, images, empty space
        case file                       // a screenshot row
        case text(isEmpty: Bool)
        case system                     // handles its own dragging
    }
    private enum State {
        case idle                       // everything goes to the interface as usual
        case pressed(NSEvent, Target)   // may still become either a click or a drag
        case moving                     // the rest of this press belongs to the window
    }
    private var state = State.idle
    /// Whether something lies on top of the rows (the menu or the move prompt), so files can't be dragged.
    var rowsAreCovered: () -> Bool = { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown: pressed(event)
        case .leftMouseDragged: dragged(event)
        case .leftMouseUp: released(event)
        case .scrollWheel:
            // The pointer may have been on the image already, for example when the arrow keys brought up this one.
            // Resting two fingers on the trackpad counts as a scroll that may begin, and comes just before a pinch.
            if event.phase == .mayBegin || event.phase == .began, isOnZoomableImage(event) { activateForGestures() }
            super.sendEvent(event)
        default: super.sendEvent(event)
        }
    }

    // MARK: Receiving pinches

    /// The app that was active before `activateForGestures`. It becomes active again when the panel hides.
    private var previousApp: NSRunningApplication?
    private var resignObserver: NSObjectProtocol?

    /// macOS only sends pinches to the active app. This panel normally gets the keyboard without making 1Shot
    /// active, so the preview calls this when the pointer is on the image.
    func activateForGestures() {
        // Without the keyboard, the user is busy in another app and merely passes over the panel
        guard isVisible, isKeyWindow else { return }
        // Not NSApp.isActive: that can also be true when only this panel has the keyboard
        guard let front = NSWorkspace.shared.frontmostApplication, front != .current else { return }
        previousApp = front
        if resignObserver == nil {
            // The user switched to another app, so there is nothing to go back to anymore
            resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in self?.previousApp = nil }
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    private func isOnZoomableImage(_ event: NSEvent) -> Bool {
        var view = contentView?.superview?.hitTest(event.locationInWindow)
        while let current = view {
            if current is ZoomScrollView { return true }
            view = current.superview
        }
        return false
    }
    /// Call before hiding the panel in favour of an app that is just being opened, so that stays in front.
    func stayAwayFromPreviousApp() { previousApp = nil }

    /// Hiding the panel has to lead back to the app the user came from, for example to paste what was copied.
    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        guard let app = previousApp else { return }
        previousApp = nil
        guard !app.isTerminated else { return }
        // Since macOS 14, an app can only take over if the active one allows it
        if #available(macOS 14.0, *) { NSApp.yieldActivation(to: app); app.activate() }
        else { app.activate(options: .activateIgnoringOtherApps) }
    }

    // MARK: Dragging

    private func pressed(_ event: NSEvent) {
        // Also recovers from a release that never arrived
        state = .idle
        let target = target(of: event)
        switch target {
        case .system:
            super.sendEvent(event)
        case .text:
            // Held back: a text field that gets a press takes all further events away from us until the release.
            // It gets the press as soon as it is clear that the window isn't being moved.
            state = .pressed(event, target)
        case .ordinary, .file:
            // Set first, as handling the press could lead to other events
            state = .pressed(event, target)
            super.sendEvent(event)      // at once, so buttons light up as usual
        }
    }

    private func dragged(_ event: NSEvent) {
        switch state {
        case .idle: super.sendEvent(event)
        case .moving: break
        case .pressed(let press, let target):
            let distance = hypot(event.locationInWindow.x - press.locationInWindow.x,
                                 event.locationInWindow.y - press.locationInWindow.y)
            let isFar = distance >= Self.threshold
            let wasHeld = event.timestamp - press.timestamp >= Self.holdTime
            switch target {
            case .file where !wasHeld:
                // The row decides when the file drag starts
                if isFar { state = .idle }
                super.sendEvent(event)
            case .text(isEmpty: false) where !wasHeld:
                if isFar { handOver(press, followedBy: event) }
            default:
                // Small movements are kept from the interface, so that a trembling hand can't start a file drag
                if isFar { moveWindow(from: press, target) }
            }
        }
    }

    private func released(_ event: NSEvent) {
        let previous = state
        state = .idle
        switch previous {
        case .moving: break             // the interface was already told that the press is over
        case .pressed(let press, .text): handOver(press, followedBy: event)
        case .idle, .pressed: super.sendEvent(event)
        }
    }

    /// Gives a text field the press that was held back. The next event goes back to the front of the queue,
    /// because the text field reads it from there while it handles the press.
    private func handOver(_ press: NSEvent, followedBy next: NSEvent) {
        state = .idle
        NSApp.postEvent(next, atStart: true)
        super.sendEvent(press)
    }

    private func moveWindow(from press: NSEvent, _ target: Target) {
        state = .moving
        if case .text = target {
            makeKey()                   // the press would have done this, but the text field never got it
        } else {
            cancelPress(press)
        }
        // The panel can be hidden with the shortcut while the button is down
        guard isVisible else { return }
        // Starting from the press, so the same spot stays under the pointer
        performDrag(with: press)
    }

    /// Ends a press without a click, by releasing it far outside the window.
    private func cancelPress(_ press: NSEvent) {
        guard let release = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -100_000, y: -100_000),
                                               modifierFlags: press.modifierFlags, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: windowNumber, context: nil, eventNumber: press.eventNumber,
                                               clickCount: press.clickCount, pressure: 0) else { return }
        super.sendEvent(release)
    }

    private func target(of event: NSEvent) -> Target {
        // Control-click opens the context menu
        if event.modifierFlags.contains(.control) { return .system }
        // Asks the window's outermost view, so that the title bar counts too. Its coordinates are the window's.
        guard let content = contentView, let hit = content.superview?.hitTest(event.locationInWindow),
              hit.isDescendant(of: content) else { return .system }
        // Going up, because the press may land on a part inside one of these
        var view: NSView? = hit
        while let current = view, current !== content {
            if current is ResizeOverlay || current is NSScroller { return .system }
            // While typing, the text is in an NSTextView inside the field
            if let text = current as? NSText {
                // A double-click selects a word, and dragging then extends that
                return event.clickCount > 1 ? .system : .text(isEmpty: text.string.isEmpty)
            }
            if let field = current as? NSTextField, field.isEditable {
                return event.clickCount > 1 ? .system : .text(isEmpty: field.stringValue.isEmpty)
            }
            view = current.superview
        }
        return !rowsAreCovered() && FileDragArea.contains(event.locationInWindow, in: self) ? .file : .ordinary
    }
}

/// Marks the part of the interface where dragging picks up a file. Used as the background of the whole list
/// rather than of each row, so a long list doesn't get extra views.
struct FileDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        Self.markers.add(marker)
        return marker
    }
    func updateNSView(_ view: Marker, context: Context) {}

    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }      // never in the way of a click
    }
    /// Weak, so markers disappear along with their list.
    private static let markers = NSHashTable<Marker>.weakObjects()

    static func contains(_ point: NSPoint, in window: NSWindow) -> Bool {
        markers.allObjects.contains { marker in
            guard marker.window === window else { return false }
            let local = marker.convert(point, from: nil)
            // visibleRect leaves out what is scrolled out of view, but can reach beyond the view itself
            return marker.bounds.contains(local) && marker.visibleRect.contains(local)
        }
    }
}
