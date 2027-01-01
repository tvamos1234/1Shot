// 1Shot: a Spotlight-style screenshot finder that lives in the menu bar.
import AppKit
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
let fm = FileManager.default
/// The app's own library. Subfolders of this are the user's folders.
let root = fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Screenshots")
let imageTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif"]
struct Shot: Identifiable, Equatable {
    let url: URL
    let date: Date
    var id: String { url.path }
    /// Key of this screenshot's thumbnail in `cache`. The preview uses it too, while it loads.
    var thumbnailKey: NSString { "\(id)|\(date.timeIntervalSince1970)" as NSString }
}
/// Remembers one trashed screenshot, so Cmd-Z can put it back.
struct TrashedShot {
    let shot: Shot       // where it was, and its date (which decides its place in the list)
    let trashURL: URL    // where it is now; the Trash may have renamed it to avoid a clash
}
/// Where macOS currently saves screenshots (Desktop unless the user changed it).
func captureFolder() -> URL {
    if let path = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") {
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    return fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
}
/// macOS tags screenshots with this attribute, whatever language the filename is in.
func isScreenshot(_ url: URL) -> Bool {
    getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0
}
/// Never overwrite a file: adds " 2", " 3"... if the name is taken.
func freeURL(_ dir: URL, _ name: String, _ ext: String) -> URL {
    var url = dir.appendingPathComponent(name).appendingPathExtension(ext)
    var n = 2
    while fm.fileExists(atPath: url.path) {
        url = dir.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
        n += 1
    }
    return url
}
/// Collects screenshots. It reacts to folder changes, so it uses no timers while idle.
final class Store: ObservableObject {
    @Published var shots: [Shot] = []
    @Published var folders: [URL] = []
    @Published var folder: URL?          // nil means "All"
    @Published var search = ""
    @Published var selected = 0
    @Published var error: String?
    /// Failure of the last file operation. Kept apart from `error`, which every rescan overwrites.
    @Published var actionError: String?
    @Published var opened = 0            // bumps each time the panel opens
    @Published var menuOpen = false      // the glass actions menu
    /// Whether the preview pane is attached to the panel. It shows `current`, so it needs no URL of its own.
    @Published var previewOpen = false {
        didSet { if previewOpen != oldValue { onPreviewToggle?(previewOpen) } }
    }
    @Published var previewWidth = PreviewLayout.idealWidth   // set by the app to what fits on the screen
    /// Lets the app resize the window in the same pass as the layout change, so nothing jumps.
    var onPreviewToggle: ((Bool) -> Void)?
    /// Whether there is so little room that opening the preview has to move the panel.
    var previewMovesPanel: (() -> Bool)?
    /// Opens the preview for the selected screenshot. Does nothing if it is already open.
    func openPreview() {
        guard !previewOpen else { return }
        guard previewMovesPanel?() == true else { previewOpen = true; return }
        // Moving the panel between the two clicks of a double-click would make the second one miss,
        // so in this case only, wait until a double-click is no longer possible
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) { [weak self] in
            self?.previewOpen = true
        }
    }
    private let queue = DispatchQueue(label: "1shot.scan", qos: .utility)
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?
    private var trashed: [TrashedShot] = []   // newest last; each Cmd-Z restores one
    var visible: [Shot] {
        shots.filter {
            (folder == nil || $0.url.deletingLastPathComponent().path == folder!.path) &&
            (search.isEmpty || $0.url.lastPathComponent.localizedCaseInsensitiveContains(search))
        }
    }
    var current: Shot? { visible.indices.contains(selected) ? visible[selected] : nil }
    /// Scans off the main thread so the UI never stalls on large folders.
    func reload() {
        let capture = captureFolder()
        queue.async {
            var found: [Shot] = [], dirs: [URL] = [], problem: String?
            func scan(_ dir: URL, onlyTagged: Bool) {
                do {
                    let items = try fm.contentsOfDirectory(at: dir,
                        includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey], options: .skipsHiddenFiles)
                    for url in items {
                        let v = try? url.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey])
                        if v?.isDirectory == true {
                            // One level of folders, only inside our library
                            if dir.path == root.path { dirs.append(url); scan(url, onlyTagged: false) }
                        } else if imageTypes.contains(url.pathExtension.lowercased()),
                                  !onlyTagged || isScreenshot(url) {
                            found.append(Shot(url: url, date: v?.creationDate ?? .distantPast))
                        }
                    }
                } catch {
                    problem = "Can't read \(dir.lastPathComponent). Check System Settings > Privacy & Security > Files and Folders."
                }
            }
            scan(root, onlyTagged: false)
            if capture.standardizedFileURL.path != root.path { scan(capture, onlyTagged: true) }
            DispatchQueue.main.async {
                let sorted = found.sorted { $0.date > $1.date }
                // A new screenshot moves every row down. Keep the one being previewed selected, or the
                // preview would switch to another image by itself.
                if self.previewOpen { self.updateShots { $0 = sorted } } else { self.shots = sorted }
                self.folders = dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }
                if let f = self.folder, !dirs.contains(where: { $0.path == f.path }) { self.folder = nil }
                self.error = problem
                self.watch(Set([root.path, capture.path] + dirs.map(\.path)))
            }
        }
    }
    /// One kernel-level watcher per folder; macOS wakes us only when contents change.
    private func watch(_ paths: Set<String>) {
        for (path, source) in watchers where !paths.contains(path) {
            source.cancel(); watchers[path] = nil
        }
        for path in paths where watchers[path] == nil {
            let fd = open(path, O_EVTONLY)
            if fd < 0 { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in self?.scheduleReload() }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers[path] = source
        }
    }
    /// Debounce: a burst of file events causes a single rescan.
    private func scheduleReload() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
    /// Runs a file operation and shows any failure instead of ignoring it.
    func attempt(_ action: () throws -> Void) {
        actionError = nil
        do { try action() } catch { actionError = error.localizedDescription }
        reload()
    }
    /// Moves a screenshot to the Trash and remembers it for undo.
    func trash(_ url: URL) {
        // Not listed any more means it was already removed, e.g. by a click on an outdated row
        guard let shot = shots.first(where: { $0.url == url }) else { return }
        attempt {
            var result: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &result)
            // Without the new location it can't be restored from here, only from the Trash itself
            if let trashURL = result as URL? { trashed.append(TrashedShot(shot: shot, trashURL: trashURL)) }
            // Update the list now rather than waiting for the rescan
            updateShots { $0.removeAll { $0.id == shot.id } }
        }
    }
    /// Puts the most recently trashed screenshot back. Returns false when there is nothing to undo.
    func undoTrash() -> Bool {
        guard let last = trashed.last else { return false }
        menuOpen = false      // the menu acts on the selected screenshot, which may change below
        attempt {
            var dir = last.shot.url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                // Its folder was deleted or renamed since, so restore to the library instead
                dir = root
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
            }
            // freeURL: another file may have taken the old name in the meantime
            let target = freeURL(dir, last.shot.url.deletingPathExtension().lastPathComponent, last.shot.url.pathExtension)
            do {
                try fm.moveItem(at: last.trashURL, to: target)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                // Gone for good: forget it, so the next Cmd-Z reaches the one before it
                trashed.removeLast()
                actionError = "Can't undo: \(last.shot.url.lastPathComponent) is no longer in the Trash."
                return
            }
            // Only forgotten once restored, so after any other failure Cmd-Z can be tried again
            trashed.removeLast()
            let restored = Shot(url: target, date: last.shot.date)
            updateShots { $0.insert(restored, at: $0.firstIndex { $0.date < restored.date } ?? $0.endIndex) }
            // Highlight it, unless the current folder or search hides it
            if let i = visible.firstIndex(of: restored) { selected = i }
        }
        return true
    }
    /// Changes the list while keeping the same screenshot selected. `selected` is a position, so it
    /// would otherwise point at a different screenshot whenever a row above it comes or goes.
    private func updateShots(_ change: (inout [Shot]) -> Void) {
        let before = current
        change(&shots)
        let now = visible     // filter once
        if let before, let i = now.firstIndex(of: before) { selected = i }
        else { selected = min(selected, max(now.count - 1, 0)) }   // it was removed: select its neighbour
    }
    func move(_ url: URL, to dir: URL) {
        guard url.deletingLastPathComponent().path != dir.path else { return }
        attempt { try fm.moveItem(at: url, to: freeURL(dir, url.deletingPathExtension().lastPathComponent, url.pathExtension)) }
    }
    func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
    }
}

/// Small text prompt used for renaming and new folders.
func ask(_ title: String, _ value: String) -> String? {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = title
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = value
    alert.accessoryView = field
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let name = field.stringValue.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
    return name.isEmpty || name.hasPrefix(".") ? nil : name
}

/// Thumbnails are made lazily, off the main thread, in a size-limited cache.
let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 200; return c }()

/// Carries an image from the background task to the UI. Safe because it is never modified after creation.
struct ImageBox: @unchecked Sendable { let image: NSImage? }

struct Thumbnail: View {
    let shot: Shot
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Color.gray.opacity(0.2) }
        }
        .frame(width: 96, height: 60)
        .task(id: shot.id) {
            let key = shot.thumbnailKey
            if let hit = cache.object(forKey: key) { image = hit; return }
            let url = shot.url
            image = await Task.detached(priority: .utility) { () -> ImageBox in
                let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: 200] as CFDictionary
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return ImageBox(image: nil) }
                return ImageBox(image: NSImage(cgImage: cg, size: .zero))
            }.value.image
            if let image { cache.setObject(image, forKey: key) }
        }
    }
}

struct Launcher: View {
    @ObservedObject var store: Store
    @FocusState private var typing: Bool
    @State private var dragged: URL?
    /// Row just selected by a click, so the list knows not to scroll for it. Cleared once handled.
    @State private var clickedID: String?

    var body: some View {
        if LiquidGlass.isSupported { glassLayout } else { classicLayout }
    }

    /// macOS 13 to 15: everything on one ordinary window.
    private var classicLayout: some View {
        HStack(spacing: LiquidGlass.gap) {
            VStack(alignment: .leading, spacing: 8) {
                searchField
                folderBar
                results
            }
            if store.previewOpen { preview }
        }
        .padding()
        .onChange(of: store.opened) { _ in typing = true }
    }

    /// macOS 26 and later: separate panes of glass floating over the desktop.
    private var glassLayout: some View {
        GlassGroup {
            HStack(spacing: LiquidGlass.gap) {
                VStack(alignment: .leading, spacing: LiquidGlass.gap) {
                    HStack(spacing: LiquidGlass.gap) {
                        HStack {
                            Image(systemName: "magnifyingglass").font(.title2).foregroundColor(.secondary)
                            searchField
                        }
                        .padding(.horizontal, 16)
                        .frame(height: LiquidGlass.controlSize)
                        .contentShape(Capsule())
                        .dragsGlassWindow()
                        .glassPane(in: Capsule())
                        // Keeps room for the actions button, which is drawn on top so its menu can expand
                        Color.clear.frame(width: LiquidGlass.controlSize, height: LiquidGlass.controlSize)
                    }
                    folderBar
                    VStack(alignment: .leading, spacing: 8) { results }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .glassPane(in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
                }
                if store.previewOpen {
                    preview
                        .padding(12)
                        .glassPane(in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
                }
            }
        }
        // While the menu is open, a click anywhere else only closes it
        .overlay {
            if store.menuOpen {
                Color.clear.contentShape(Rectangle()).onTapGesture { store.menuOpen = false }
            }
        }
        .overlay(alignment: .topTrailing) {
            // Stays above the list, where its button was, when the preview is attached on the right
            actionMenu.padding(.trailing, store.previewOpen ? store.previewWidth + LiquidGlass.gap : 0)
        }
        .padding(LiquidGlass.margin)
        .ignoresSafeArea()             // the hidden title bar would otherwise push everything down
        .onChange(of: store.opened) { _ in typing = true }
        // The selected screenshot can vanish while the menu is open (deleted, filtered out)
        .onChange(of: store.current) { shot in if shot == nil { store.menuOpen = false } }
    }

    @ViewBuilder private var actionMenu: some View {
        if #available(macOS 26.0, *) {
            GlassActionMenu(isOpen: $store.menuOpen, isEnabled: store.current != nil) {
                if let shot = store.current { shotActions(shot.url) { store.menuOpen = false } }
            }
        }
    }

    /// The attached preview. Its total width is fixed, so widening the window by the same amount
    /// leaves the list exactly where it was.
    private var preview: some View {
        ScreenshotPreview(shot: store.current) { store.previewOpen = false }
            .frame(width: store.previewWidth - (LiquidGlass.isSupported ? 24 : 0))   // 24: the glass pane's padding
    }

    private var searchField: some View {
        TextField("Search screenshots", text: $store.search)
            .textFieldStyle(.plain).font(.title)
            .focused($typing)
            .onChange(of: store.search) { _ in store.selected = 0 }
    }

    private var folderBar: some View {
        ScrollView(.horizontal) {
            HStack {
                chip("All", nil)
                ForEach(store.folders, id: \.self) { chip($0.lastPathComponent, $0) }
                Button("+ Folder") {
                    if let n = ask("New folder name", "") {
                        store.attempt { try fm.createDirectory(at: root.appendingPathComponent(n), withIntermediateDirectories: false) }
                    }
                }
                .folderChip(selected: false)
            }
            .background(OverlayScrollBars())
        }
        .unclippedGlass()
    }

    @ViewBuilder private var results: some View {
        let shots = store.visible      // filter once per update, not once per use
        if let error = store.error { Text(error).font(.caption).foregroundColor(.red) }
        if let error = store.actionError { Text(error).font(.caption).foregroundColor(.red) }
        if shots.isEmpty { Text("No screenshots found").foregroundColor(.secondary) }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(shots.enumerated()), id: \.element.id) { i, shot in row(i, shot) }
                }
                .background(OverlayScrollBars())
            }
            .onChange(of: store.selected) { _ in
                // A clicked row is already under the pointer. Scrolling a half-visible one into view
                // would move it away between the two clicks of a double-click.
                let wasClicked = clickedID != nil && clickedID == store.current?.id
                clickedID = nil
                if wasClicked { return }
                if let id = store.current?.id { proxy.scrollTo(id) }
            }
        }
        Text("↑↓ select   ↩ open   ⌘↩ copy   ⌘Z undo trash   esc close").font(.caption).foregroundColor(.secondary)
    }

    /// Folder button; screenshots can be dropped onto it.
    func chip(_ name: String, _ url: URL?) -> some View {
        Button(name) { store.folder = url; store.selected = 0 }
            .folderChip(selected: store.folder?.path == url?.path)
            .onDrop(of: [.fileURL], isTargeted: nil) { _ in
                guard let file = dragged else { return false }
                dragged = nil
                store.move(file, to: url ?? root)
                return true
            }
    }

    func row(_ i: Int, _ shot: Shot) -> some View {
        let url = shot.url
        return HStack {
            Thumbnail(shot: shot)
            VStack(alignment: .leading) {
                Text(url.lastPathComponent).lineLimit(1)
                Text(shot.date, style: .date).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            trashButton(url)
        }
        .padding(4)
        .background(i == store.selected ? Color.accentColor.opacity(0.25) : .clear)
        .cornerRadius(LiquidGlass.isSupported ? 12 : 6)   // 12 follows the curve of the glass pane
        .contentShape(Rectangle())
        // Two stacked onTapGestures would make every single click wait for the double-click interval
        // to pass. Recognised simultaneously, the first click selects at once and a second one opens.
        // (Not .simultaneousGesture, which would also select the row when its trash button is clicked.)
        .gesture(
            TapGesture(count: 2).onEnded { NSWorkspace.shared.open(url) }
                .simultaneously(with: TapGesture().onEnded { select(i, shot) })
        )
        .onDrag {
            dragged = url
            return NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        .contextMenu { shotActions(url) }
    }

    /// Selects a clicked row and opens the preview. Selecting does nothing if it is already selected (such as
    /// on the second half of a double-click), which avoids a pointless redraw and leaves no stale `clickedID` behind.
    private func select(_ i: Int, _ shot: Shot) {
        // `defer` runs this last, on every path: after the selection changed, so the preview never flashes the
        // previous screenshot, and also if the row was already selected, as the first one is from the start
        defer { store.openPreview() }
        guard store.selected != i else { return }
        clickedID = shot.id
        store.selected = i
    }

    /// Trash button at the right end of a row. There is no confirmation, because Cmd-Z undoes it.
    private func trashButton(_ url: URL) -> some View {
        Button {
            // The next row slides under the pointer, so the second half of an accidental
            // double-click would trash that one too. (clickCount is only valid for mouse events.)
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            store.trash(url)
        } label: {
            // Apple's own trash symbol (SF Symbols), as used in Mail and Notes. Adapts to light and dark mode.
            Image(systemName: "trash").font(.title3).foregroundColor(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())     // the whole square is clickable, not just the icon
        }
        .buttonStyle(.plain)
        .help("Move to Trash (⌘Z to undo)")
        .accessibilityLabel("Move \(url.lastPathComponent) to Trash")
    }

    /// Actions for one screenshot, shared by the right-click menu and the glass menu.
    /// `done` runs first, so the glass menu can close before a dialog appears.
    @ViewBuilder func shotActions(_ url: URL, done: @escaping () -> Void = {}) -> some View {
        Button("Open") { done(); NSWorkspace.shared.open(url) }
        Button("Copy") { done(); store.copy(url) }
        Button("Rename…") {
            done()
            if let n = ask("Rename screenshot", url.deletingPathExtension().lastPathComponent),
               n != url.deletingPathExtension().lastPathComponent {
                store.attempt { try fm.moveItem(at: url, to: freeURL(url.deletingLastPathComponent(), n, url.pathExtension)) }
            }
        }
        Menu("Move to") {
            Button("Library") { done(); store.move(url, to: root) }
            ForEach(store.folders, id: \.self) { f in Button(f.lastPathComponent) { done(); store.move(url, to: f) } }
        }
        Button("Show in Finder") { done(); NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Move to Trash") { done(); store.trash(url) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    var panel: NSPanel!
    var status: NSStatusItem!
    var hotKey: EventHotKeyRef?
    /// How the panel was changed to fit the preview, so closing it can undo exactly that.
    private var previewResize: (growth: CGFloat, shift: CGFloat, x: CGFloat)?

    func applicationDidFinishLaunching(_ note: Notification) {
        do { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { store.error = error.localizedDescription }

        // A floating, title-less panel that behaves like Spotlight
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                        styleMask: [.titled, .fullSizeContentView, .resizable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        LiquidGlass.prepare(panel)
        panel.contentView = NSHostingView(rootView: Launcher(store: store))
        store.onPreviewToggle = { [weak self] open in self?.resizeForPreview(open) }
        store.previewMovesPanel = { [weak self] in
            guard let self, let edges = self.screenEdges() else { return false }
            return edges.right - self.panel.frame.maxX - LiquidGlass.gap < PreviewLayout.minWidth
        }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "📸"
        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide (⌃⌥S)", action: #selector(toggle), keyEquivalent: "")
        let login = menu.addItem(withTitle: "Start at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu

        // Keyboard control while the panel is focused
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            let s = self.store
            // Cmd-Z, compared by character because Z sits elsewhere on some keyboard layouts.
            // Caps Lock is ignored; Shift-Cmd-Z (redo) is not ours.
            if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               event.characters?.lowercased() == "z" {
                if event.isARepeat { return nil }        // holding the keys restores only one
                return s.undoTrash() ? nil : event       // nothing to undo: let the system handle it
            }
            switch Int(event.keyCode) {
            case kVK_DownArrow: s.selected = min(s.selected + 1, max(s.visible.count - 1, 0))
            case kVK_UpArrow: s.selected = max(s.selected - 1, 0)
            case kVK_Escape:
                if s.menuOpen { s.menuOpen = false }                  // close the menu first
                else if s.previewOpen { s.previewOpen = false }       // then the preview
                else { self.panel.orderOut(nil) }
            case kVK_Return:
                guard let url = s.current?.url else { return nil }
                if event.modifierFlags.contains(.command) { s.copy(url) } else { NSWorkspace.shared.open(url) }
                self.panel.orderOut(nil)
            default: return event
            }
            return nil
        }

        // Global shortcut: Control + Option + S (needs no Accessibility permission)
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            (NSApp.delegate as? AppDelegate)?.toggle()
            return noErr
        }, 1, &spec, nil, nil)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey),
                                         EventHotKeyID(signature: 0x53484F54, id: 1),
                                         GetApplicationEventTarget(), 0, &hotKey)
        if result != noErr { status.button?.title = "📸 shortcut unavailable" }

        store.reload()
    }

    @objc func toggle() {
        if panel.isVisible { panel.orderOut(nil); return }
        store.search = ""
        store.selected = 0
        store.menuOpen = false
        store.previewOpen = false // before centering, as it changes the panel's width
        store.actionError = nil   // don't greet the user with an old failure
        store.reload()            // also picks up a changed save location
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        DispatchQueue.main.async { self.store.opened += 1 }   // focus the search field
    }
    /// How far the panel may reach. The glass window has a transparent margin, which may hang over the screen edge.
    private func screenEdges() -> (left: CGFloat, right: CGFloat)? {
        guard let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let margin = LiquidGlass.isSupported ? LiquidGlass.margin : 0
        return (screen.minX - margin, screen.maxX + margin)
    }
    /// Widens the panel to the right for the preview, or takes that space away again.
    private func resizeForPreview(_ open: Bool) {
        var frame = panel.frame
        if open {
            guard let (left, right) = screenEdges() else { return }
            // Prefer a narrower preview over moving the panel, which would pull the list from under the pointer
            let room = right - frame.maxX - LiquidGlass.gap
            store.previewWidth = min(max(room, PreviewLayout.minWidth), PreviewLayout.idealWidth)
            let oldWidth = frame.width, oldX = frame.minX
            // If even the minimum doesn't fit, move left; on a very small screen the list gives up some width
            frame.size.width = max(min(oldWidth + LiquidGlass.gap + store.previewWidth, right - left), oldWidth)
            if frame.maxX > right { frame.origin.x = max(right - frame.width, left) }
            previewResize = (frame.width - oldWidth, oldX - frame.minX, frame.minX)
        } else {
            guard let change = previewResize else { return }
            previewResize = nil
            // The lower limit matters if the user made the window narrower while the preview was open
            frame.size.width = max(frame.width - change.growth, 320)
            // Move back only if the user hasn't moved the window in the meantime
            if frame.minX == change.x { frame.origin.x += change.shift }
        }
        panel.setFrame(frame, display: true)
    }
    @objc func toggleLogin(_ item: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { store.error = error.localizedDescription }
        item.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
