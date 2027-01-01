// The screenshot preview: a pane attached to the right side of the main panel.
//
// How it works
// - It is part of the same window. AppDelegate widens the panel to make room (see resizeForPreview),
//   so no second window is ever created.
// - It always shows the selected screenshot, so clicks, the arrow keys, search and trash all update it.
// - The trackpad zooms and moves the image (see ZoomableImage.swift). Each screenshot starts out fitting the pane.
//
// What keeps it fast
// - Images are decoded off the main thread and scaled down while decoding, so even a 6K screenshot
//   never has to be held in memory at full size.
// - While the sharp image loads, the small thumbnail from the list stands in for it.
// - Zooming in loads a sharper image, but only when the gesture has ended and the file has more detail to show.
// - Moving on to another screenshot cancels the load of the previous one.
import AppKit
import ImageIO
import SwiftUI

enum PreviewLayout {
    static let idealWidth: CGFloat = 420
    /// Used when there is little room next to the panel. Any narrower and the preview isn't useful.
    static let minWidth: CGFloat = 300
}

/// Why a screenshot can't be shown. The text is displayed in the pane.
enum PreviewError: LocalizedError {
    case missing, unreadable
    var errorDescription: String? {
        switch self {
        case .missing: return "This screenshot was moved or deleted."
        case .unreadable: return "This screenshot can't be read. It may be damaged, or 1Shot may not have access to it."
        }
    }
}

/// Decodes screenshots at preview size and keeps the most recent ones.
enum PreviewLoader {
    /// Longest side in pixels: sharp on a Retina display at the normal size of the pane.
    private static let maxPixels = 1600
    /// Limit for a pane that was made very large, so memory use stays reasonable.
    private static let largestPixels = 6400
    /// Resolution to decode at for a pane of this size. Goes up in steps of two, so that most changes
    /// of size can keep using the image that is already loaded.
    static func resolution(for pixels: CGFloat) -> Int {
        var result = maxPixels
        while CGFloat(result) < pixels, result < largestPixels { result *= 2 }
        return result
    }
    /// Limited by memory (64 MB) rather than count, because image sizes vary a lot. Thread-safe.
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>(); c.totalCostLimit = 64 * 1024 * 1024; return c
    }()

    /// Being `nonisolated` and `async`, this runs off the main thread, yet is still cancelled together
    /// with the view's task (a detached task would not be).
    nonisolated static func load(_ url: URL, resolution: Int) async throws -> ImageBox {
        // Holding an arrow key passes many screenshots; only decode the one it stops at
        try await Task.sleep(nanoseconds: 60_000_000)

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            // Distinguish "gone" from "no permission", since the user fixes them differently
            throw FileManager.default.fileExists(atPath: url.path) ? PreviewError.unreadable : PreviewError.missing
        }
        // The modification date is in the key so an edited screenshot isn't shown in its old version
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(modified)|\(resolution)" as NSString
        if let hit = cache.object(forKey: key) { return ImageBox(image: hit) }

        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,   // respect the photo's rotation
                       kCGImageSourceShouldCacheImmediately: true,         // decode here, not while drawing
                       kCGImageSourceThumbnailMaxPixelSize: resolution] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw PreviewError.unreadable }
        // One point per pixel of the original file, even if decoded smaller. The view needs this to know how
        // far it can be enlarged. Comparing the longest sides works for rotated photos too.
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let original = max(info?[kCGImagePropertyPixelWidth] as? CGFloat ?? 0, info?[kCGImagePropertyPixelHeight] as? CGFloat ?? 0)
        let scale = max(original / CGFloat(max(cg.width, cg.height)), 1)
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) * scale, height: CGFloat(cg.height) * scale))
        cache.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return ImageBox(image: image)
    }
}

/// Contents of the preview pane. `shot` is nil when nothing is selected, e.g. a search without results;
/// the pane then stays open, so the window doesn't change size while the user types.
struct ScreenshotPreview: View {
    let shot: Shot?
    /// Longest side of the pane in pixels, which decides how sharp the image must be.
    let pixels: CGFloat
    let close: () -> Void

    /// Outcome of the last load. It remembers which screenshot it belongs to, so the previous image is
    /// never shown under the name of the next one.
    private struct Loaded {
        let id: String
        let image: NSImage?
        let message: String?
    }
    @State private var loaded: Loaded?
    /// How far the image is zoomed in. Like `loaded`, it remembers its screenshot, so that the next one isn't
    /// decoded at the zoom of the previous one.
    private struct Zoom {
        let id: String
        let scale: CGFloat
    }
    @State private var zoom: Zoom?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(shot?.url.lastPathComponent ?? "Preview")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Button(action: close) {
                    Image(systemName: "xmark").foregroundColor(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())     // the whole square is clickable, not just the icon
                }
                .buttonStyle(.plain)
                .help("Close preview (esc)")
                .accessibilityLabel("Close preview")
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Restarts for each screenshot and is cancelled when the pane closes. Also restarts when the pane
        // has outgrown the image or the user zoomed in; the current one stays visible until the sharper one is ready.
        .task(id: LoadID(shot: shot?.id, resolution: resolution)) { await load() }
    }
    private struct LoadID: Equatable { let shot: String?; let resolution: Int }
    private var resolution: Int {
        // Zooming needs more pixels, but never more than the file has (an image's size is that of its file)
        guard let shot, let zoom, zoom.id == shot.id, let size = loaded?.id == shot.id ? loaded?.image?.size : nil else {
            return PreviewLoader.resolution(for: pixels)
        }
        return PreviewLoader.resolution(for: max(pixels, min(pixels * zoom.scale, max(size.width, size.height))))
    }

    @ViewBuilder private var content: some View {
        if let shot {
            let result = loaded?.id == shot.id ? loaded : nil
            if let image = result?.image {
                // Fits the image in the pane, but leaves small screenshots at their real size
                ZoomableImage(image: image, displayScale: displayScale, label: "Preview of \(shot.url.lastPathComponent)") {
                    zoom = Zoom(id: shot.id, scale: $0)
                }
                .id(shot.id)     // a new view for each screenshot, so it starts out fitting the pane
            } else if let message = result?.message {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").font(.title)
                    Text(message).multilineTextAlignment(.center)
                }
                .foregroundColor(.secondary)
            } else if let thumbnail = cache.object(forKey: shot.thumbnailKey) {
                Image(nsImage: thumbnail).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
            }
        } else {
            Text("No screenshot selected").foregroundColor(.secondary)
        }
    }

    private func load() async {
        guard let shot else { loaded = nil; return }
        do {
            let image = try await PreviewLoader.load(shot.url, resolution: resolution).image
            if Task.isCancelled { return }      // another screenshot was selected in the meantime
            loaded = Loaded(id: shot.id, image: image, message: nil)
        } catch {
            // Cancelling also ends up here, and isn't a failure to report
            if Task.isCancelled { return }
            loaded = Loaded(id: shot.id, image: nil, message: error.localizedDescription)
        }
    }
}
