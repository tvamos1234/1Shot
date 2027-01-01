// The green bar above the panes: shows that a screenshot is being moved, and how that ended.
//
// How it works
// - MoveBar holds what the bar says and decides when it disappears. Kept apart from `Store`, so that progress
//   only redraws the bar.
// - Store.barOpen says whether it takes up space. The window then grows upwards by PaneGeometry.barSpace (see
//   AppDelegate.resizeForBar), so the panes keep their size and place.
// - Its height is fixed. Otherwise the window would change size with every message.
import AppKit
import SwiftUI

final class MoveBar: ObservableObject {
    enum Content {
        case moving(Double?)                        // progress from 0 to 1; nil within one disk, where it is instant
        case done(String, undo: FileAction?)
        case failed(String)
    }
    @Published private(set) var content = Content.moving(nil)
    @Published private(set) var isLeaving = false   // fading out
    /// The bar stays while the pointer is on it.
    var isHovered = false { didSet { if !isHovered, oldValue { startTimer() } } }
    /// Called with true when the bar needs space, and with false when it is gone.
    var onToggle: ((Bool) -> Void)?
    private var timer: DispatchWorkItem?

    func show(_ new: Content) {
        timer?.cancel()
        isLeaving = false
        content = new
        onToggle?(true)
        startTimer()
    }
    func showProgress(_ fraction: Double) {
        if case .moving = content { content = .moving(fraction) }
    }
    /// Takes away a result. A move that is still running stays visible.
    func dismiss() {
        if case .moving = content { return }
        close()
    }
    /// The panel was opened again: a success is old news, but a failure may not have been seen yet.
    func panelOpened() {
        if case .failed = content { startTimer() } else { dismiss() }
    }
    /// Whether the panel is on screen.
    var isPanelVisible: () -> Bool = { true }

    private func close() {
        timer?.cancel()
        isHovered = false
        timer?.cancel()
        isLeaving = false
        onToggle?(false)
    }
    private func startTimer() {
        timer?.cancel()
        let seconds: Double
        switch content {
        case .moving: return
        case .done: seconds = 6
        case .failed: seconds = 10
        }
        after(seconds) { $0.leave() }
    }
    private func leave() {
        if isHovered { return }                     // starts again when the pointer leaves
        if case .failed = content, !isPanelVisible() { return }
        // Changing the window now would interrupt a pane that is being resized, or a click
        if NSEvent.pressedMouseButtons != 0 { after(0.5) { $0.leave() }; return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { close(); return }
        isLeaving = true
        after(MoveBarView.fade) { $0.close() }
    }
    private func after(_ seconds: Double, _ action: @escaping (MoveBar) -> Void) {
        let work = DispatchWorkItem { [weak self] in if let self { action(self) } }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

struct MoveBarView: View {
    static let fade = 0.2
    @ObservedObject var bar: MoveBar
    let undo: (FileAction) -> Void
    @State private var hasAppeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var windowState

    /// Dark enough for white text, unlike the system's own green.
    private static let green = Color(red: 0.05, green: 0.48, blue: 0.2)

    var body: some View {
        let isVisible = hasAppeared && !bar.isLeaving
        HStack(spacing: 10) {
            switch bar.content {
            case .moving(let fraction):
                Image(systemName: "folder").accessibilityHidden(true)
                Text("Moving…")
                if let fraction {
                    ProgressView(value: fraction).progressViewStyle(.linear).tint(textColor)
                        .accessibilityLabel("Moving")
                }
                Spacer(minLength: 0)
            case .done(let text, let action):
                message(text, icon: "checkmark.circle.fill")
                if let action {
                    Button { undo(action) } label: {
                        Text("Undo").fontWeight(.semibold)
                            .padding(.horizontal, 12).padding(.vertical, 2)
                            .background(textColor.opacity(0.2), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Undo this move (⌘Z)")
                    .accessibilityLabel("Undo move")
                }
            case .failed(let text):
                message(text, icon: "exclamationmark.triangle.fill")
            }
        }
        .font(.callout)
        .foregroundColor(textColor)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(GreenBar(color: Self.green))
        .onHover { bar.isHovered = $0 }
        .opacity(isVisible ? 1 : 0)
        .offset(y: isVisible || reduceMotion ? 0 : 8)
        // Reduce Motion: appears and disappears at once
        .animation(reduceMotion ? nil : .easeOut(duration: Self.fade), value: isVisible)
        .onAppear { hasAppeared = true }
        .accessibilityElement(children: .contain)
    }

    /// The system fades the tint of glass in inactive windows, where white text would be unreadable.
    private var textColor: Color { LiquidGlass.isSupported && windowState == .inactive ? .primary : .white }

    @ViewBuilder private func message(_ text: String, icon: String) -> some View {
        Image(systemName: icon).accessibilityHidden(true)
        // A message too long for one line gets two smaller ones. The tooltip has the rest of an exceptionally long name.
        ViewThatFits(in: .horizontal) {
            Text(text).lineLimit(1)
            Text(text).font(.system(size: 10)).lineLimit(2).truncationMode(.middle)
        }
        .help(text)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Green glass, or plain green before macOS 26.
private struct GreenBar: ViewModifier {
    let color: Color
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(color), in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
        } else {
            content.background(color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// Makes the bar as wide as the panes below it.
struct AbovePanes: ViewModifier {
    @ObservedObject var sizes: PaneSizes
    let previewOpen: Bool
    func body(content: Content) -> some View {
        content.frame(width: PaneGeometry.panesWidth(sizes.value, previewOpen: previewOpen), height: PaneGeometry.barHeight)
    }
}
