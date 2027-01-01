// ShotShelf: a Spotlight-style screenshot finder that lives in the menu bar.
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
    @Published var opened = 0            // bumps each time the panel opens

    private let queue = DispatchQueue(label: "shotshelf.scan", qos: .utility)
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?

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
                self.shots = found.sorted { $0.date > $1.date }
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
        do { try action() } catch { self.error = error.localizedDescription }
        reload()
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
            let key = "\(shot.id)|\(shot.date.timeIntervalSince1970)" as NSString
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search screenshots", text: $store.search)
                .textFieldStyle(.plain).font(.title)
                .focused($typing)
                .onChange(of: store.search) { _ in store.selected = 0 }
            ScrollView(.horizontal) {
                HStack {
                    chip("All", nil)
                    ForEach(store.folders, id: \.self) { chip($0.lastPathComponent, $0) }
                    Button("+ Folder") {
                        if let n = ask("New folder name", "") {
                            store.attempt { try fm.createDirectory(at: root.appendingPathComponent(n), withIntermediateDirectories: false) }
                        }
                    }
                }
            }
            if let error = store.error { Text(error).font(.caption).foregroundColor(.red) }
            if store.visible.isEmpty { Text("No screenshots found").foregroundColor(.secondary) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(store.visible.enumerated()), id: \.element.id) { i, shot in row(i, shot) }
                    }
                }
                .onChange(of: store.selected) { _ in
                    if let id = store.current?.id { proxy.scrollTo(id) }
                }
            }
            Text("↑↓ select   ↩ open   ⌘↩ copy   esc close").font(.caption).foregroundColor(.secondary)
        }
        .padding()
        .onChange(of: store.opened) { _ in typing = true }
    }

    /// Folder button; screenshots can be dropped onto it.
    func chip(_ name: String, _ url: URL?) -> some View {
        Button(name) { store.folder = url; store.selected = 0 }
            .buttonStyle(.bordered)
            .tint(store.folder?.path == url?.path ? .accentColor : .gray)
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
        }
        .padding(4)
        .background(i == store.selected ? Color.accentColor.opacity(0.25) : .clear)
        .cornerRadius(6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .onTapGesture { store.selected = i }
        .onDrag {
            dragged = url
            return NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Copy") { store.copy(url) }
            Button("Rename…") {
                if let n = ask("Rename screenshot", url.deletingPathExtension().lastPathComponent),
                   n != url.deletingPathExtension().lastPathComponent {
                    store.attempt { try fm.moveItem(at: url, to: freeURL(url.deletingLastPathComponent(), n, url.pathExtension)) }
                }
            }
            Menu("Move to") {
                Button("Library") { store.move(url, to: root) }
                ForEach(store.folders, id: \.self) { f in Button(f.lastPathComponent) { store.move(url, to: f) } }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Move to Trash") { store.attempt { try fm.trashItem(at: url, resultingItemURL: nil) } }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    var panel: NSPanel!
    var status: NSStatusItem!
    var hotKey: EventHotKeyRef?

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
        panel.contentView = NSHostingView(rootView: Launcher(store: store))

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
            switch Int(event.keyCode) {
            case kVK_DownArrow: s.selected = min(s.selected + 1, max(s.visible.count - 1, 0))
            case kVK_UpArrow: s.selected = max(s.selected - 1, 0)
            case kVK_Escape: self.panel.orderOut(nil)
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
        store.reload()            // also picks up a changed save location
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { self.store.opened += 1 }   // focus the search field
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
