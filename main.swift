// 1Shot: a Spotlight-style screenshot finder that lives in the menu bar.
import AppKit
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
let fm = FileManager.default
/// The app's own library. Subfolders of this are the user's folders.
let root = fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Screenshots")
/// The folders in here are destinations too, and macOS screenshots inside them are listed.
let desktop = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
let imageTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif"]
struct Shot: Identifiable, Equatable {
    let url: URL
    let date: Date
    var id: String { url.path }
    /// Key of this screenshot's thumbnail in `cache`. The preview uses it too, while it loads.
    var thumbnailKey: NSString { "\(id)|\(date.timeIntervalSince1970)" as NSString }
}
/// A folder that screenshots can be moved to, at any depth.
struct Folder: Identifiable, Equatable {
    enum Place: Int { case library, desktop }      // in the order in which they are listed
    let url: URL
    let place: Place
    let path: [String]      // names from the place down, e.g. ["Work", "2026", "Receipts"]. Empty for the place itself.
    /// The names to compare typed text with, starting with that of the place. Prepared once, because there can
    /// be thousands of folders and they are all compared on every letter.
    let searchPath: [String]
    init(url: URL, place: Place, path: [String]) {
        self.url = url
        self.place = place
        // A name can end in a space, which nobody can see or would type. `url` keeps the real name.
        self.path = path.map { $0.trimmingCharacters(in: .whitespaces) }
        searchPath = ([place == .library ? "library" : "desktop"] + self.path).map(FolderSearch.fold)
    }
    func subfolder(_ name: String) -> Folder {
        Folder(url: url.appendingPathComponent(name, isDirectory: true), place: place, path: path + [name])
    }
    var id: String { url.path }
    var name: String { path.last ?? "" }
    /// Full path for display, so that folders with the same name can be told apart.
    var title: String {
        if place == .library { return path.isEmpty ? "Library" : path.joined(separator: " › ") }
        return (["Desktop"] + path).joined(separator: " › ")
    }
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
/// The one true path of an existing file or folder, without symbolic links and in its actual upper and lower case.
func canonicalPath(_ url: URL) -> String? {
    // A fresh URL, because URLs cache their values
    try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
}
/// Whether two URLs lead to the same place, even if only one of them goes through a symbolic link (a rescan
/// returns real paths). The file itself doesn't have to exist.
func isSamePlace(_ a: URL, _ b: URL) -> Bool {
    if a.path == b.path { return true }
    guard a.lastPathComponent == b.lastPathComponent, let dir = canonicalPath(a.deletingLastPathComponent()) else { return false }
    return dir == canonicalPath(b.deletingLastPathComponent())
}
/// Never overwrite a file: adds " 2", " 3"... if the name is taken by another file than `source`. (It can be taken
/// by `source` itself when only upper and lower case differ.)
func freeURL(_ dir: URL, _ name: String, _ ext: String, for source: URL) -> URL {
    var url = dir.appendingPathComponent(name).appendingPathExtension(ext)
    var n = 2
    let own = canonicalPath(source)
    while fm.fileExists(atPath: url.path), own == nil || canonicalPath(url) != own {
        url = dir.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
        n += 1
    }
    return url
}
/// Collects screenshots. It reacts to folder changes, so it uses no timers while idle.
final class Store: ObservableObject {
    @Published var shots: [Shot] = []
    @Published var folders: [Folder] = []   // all levels, including the library and the Desktop themselves
    @Published var folder: URL?          // nil means "All"
    @Published var search = ""
    @Published var selected = 0
    @Published var error: String?
    /// Failure of the last file operation. Kept apart from `error`, which every rescan overwrites.
    @Published var actionError: String?
    @Published var opened = 0            // bumps each time the panel opens
    @Published var menuOpen = false      // the glass actions menu
    @Published var movePrompt: MovePrompt?   // open while the user types where a screenshot should go
    /// Whether the preview pane is attached to the panel. It shows `current`, so it needs no URL of its own.
    @Published var previewOpen = false {
        didSet { if previewOpen != oldValue { onPreviewToggle?(previewOpen) } }
    }
    /// Whether there is room for the green bar above the panes. What it says is in `bar`.
    @Published private(set) var barOpen = false {
        didSet { if barOpen != oldValue { onBarToggle?(barOpen) } }
    }
    let bar = MoveBar()                  // not @Published: progress must not redraw everything
    private let history = FileHistory()
    /// Reads a message aloud if VoiceOver is on.
    var announce: ((String) -> Void)?
    let panes = PaneSizes()              // not @Published: resizing must not redraw everything
    /// Longest side of the preview in pixels. Only updated after a resize, so dragging doesn't reload the image.
    @Published var previewPixels: CGFloat = 0
    /// Lets the app resize the window in the same pass as the layout change, so nothing jumps.
    var onPreviewToggle: ((Bool) -> Void)?
    var onBarToggle: ((Bool) -> Void)?
    init() {
        bar.onToggle = { [weak self] open in self?.barOpen = open }
        history.onEvent = { [weak self] event in self?.handle(event) }
    }
    /// Call before quitting. Returns false if nothing is being moved; otherwise stops that and then calls `done`.
    func stopMoving(_ done: @escaping () -> Void) -> Bool { history.stop(done) }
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
    private var treeWatcher: (stream: FSEventStreamRef, paths: [String])?
    private var captureWatcher: (path: String, source: DispatchSourceFileSystemObject)?
    private var pending: DispatchWorkItem?
    /// For looking up new screenshots. Separate from `queue`, so that they never wait for a full scan.
    private let arrivalQueue = DispatchQueue(label: "1shot.arrivals", qos: .userInitiated)
    /// Screenshots listed by `addNewCaptures`, until a scan that started later has had the chance to find them.
    private var arrivals: [(shot: Shot, time: DispatchTime)] = []
    var visible: [Shot] {
        // A folder also shows what is in its subfolders. The slash keeps "Work" from matching "Work 2".
        let inside = folder.map { $0.path + "/" }
        return shots.filter {
            (inside == nil || $0.url.path.hasPrefix(inside!)) &&
            (search.isEmpty || $0.url.lastPathComponent.localizedCaseInsensitiveContains(search))
        }
    }
    var current: Shot? { visible.indices.contains(selected) ? visible[selected] : nil }
    /// Scans off the main thread so the UI never stalls on large folders.
    func reload() {
        let capture = captureFolder()
        queue.async {
            let started = DispatchTime.now()
            var found: [Shot] = [], dirs: [Folder] = [], problem: String?
            let keys: Set<URLResourceKey> = [.creationDateKey, .isDirectoryKey, .isPackageKey]
            /// `folder` is nil for a capture folder elsewhere, whose subfolders are left alone.
            /// Outside the library only tagged screenshots count, not the user's other images.
            func scan(_ dir: URL, as folder: Folder?) {
                if let folder { dirs.append(folder) }
                do {
                    let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
                    for url in items {
                        let v = try? url.resourceValues(forKeys: keys)
                        // A symbolic link doesn't count as a directory, so links can't lead us round in circles
                        if v?.isDirectory == true {
                            // Packages look like single files in Finder, so they aren't folders here either
                            guard let folder, v?.isPackage != true else { continue }
                            scan(url, as: Folder(url: url, place: folder.place, path: folder.path + [url.lastPathComponent]))
                        } else if imageTypes.contains(url.pathExtension.lowercased()),
                                  folder?.place == .library || isScreenshot(url) {
                            found.append(Shot(url: url, date: v?.creationDate ?? .distantPast))
                        }
                    }
                } catch {
                    // Not a problem: a subfolder deleted during the scan, or a locked one somewhere on the Desktop
                    if let folder, !folder.path.isEmpty, folder.place == .desktop || !fm.fileExists(atPath: dir.path) { return }
                    problem = "Can't read \(dir.lastPathComponent). Check System Settings > Privacy & Security > Files and Folders."
                }
            }
            scan(root, as: Folder(url: root, place: .library, path: []))
            scan(desktop, as: Folder(url: desktop, place: .desktop, path: []))
            // The capture folder is usually one of these. Scanning it again would list its screenshots twice.
            // (Only folders with the right name are looked up, as that is slow for thousands of them.)
            let capturePath = canonicalPath(capture)
            let captureName = capturePath.map { ($0 as NSString).lastPathComponent }
            let captureDone = dirs.contains {
                $0.path.isEmpty || $0.url.lastPathComponent == captureName ? capturePath != nil && canonicalPath($0.url) == capturePath : false
            }
            if !captureDone { scan(capture, as: nil) }
            dirs.sort { a, b in
                if a.place != b.place { return a.place.rawValue < b.place.rawValue }
                // Level by level, so that subfolders directly follow their parent
                return a.path.lexicographicallyPrecedes(b.path) { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            DispatchQueue.main.async {
                // A screenshot taken during this scan may have been missed by it. Don't let it vanish from the
                // list until the next scan, unless it is really gone.
                self.arrivals.removeAll { $0.time <= started }
                for (shot, _) in self.arrivals where fm.fileExists(atPath: shot.url.path)
                    && !found.contains(where: { isSamePlace($0.url, shot.url) }) { found.append(shot) }
                let sorted = found.sorted { $0.date > $1.date }
                // A new screenshot moves every row down. Keep the one being previewed selected, or the
                // preview would switch to another image by itself.
                if self.previewOpen { self.updateShots { $0 = sorted } } else { self.shots = sorted }
                self.folders = dirs
                self.movePrompt?.refresh(dirs)
                if let f = self.folder, !dirs.contains(where: { $0.id == f.path }) { self.folder = nil }
                self.error = problem
                // Its screenshot was moved or deleted outside the app
                if let prompt = self.movePrompt, !found.contains(where: { $0.url.path == prompt.url.path }) {
                    self.movePrompt = nil
                    self.actionError = "Can't move \(prompt.url.lastPathComponent): it was moved or deleted."
                }
                self.watchTrees()
                self.watchCapture(capture.path)
            }
        }
    }
    /// One system-wide event stream covers the library and the Desktop at every depth, however many folders
    /// they have. macOS wakes us only when something changes.
    private func watchTrees() {
        guard treeWatcher == nil else { return }
        // The stream holds a plain pointer to this object. Safe, because the Store lives as long as the app.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let changed: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let list = UnsafeBufferPointer(start: paths.assumingMemoryBound(to: UnsafePointer<CChar>.self), count: count)
            Unmanaged<Store>.fromOpaque(info).takeUnretainedValue().treeChanged(list.map { String(cString: $0) })
        }
        // Events carry real paths, so a folder behind a symbolic link must be watched at its real location
        let paths = [root, desktop].map { canonicalPath($0) ?? $0.path }
        guard let stream = FSEventStreamCreate(nil, changed, &context, paths as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {      // tried again at the next rescan
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        treeWatcher = (stream, paths)
        scheduleReload()     // catches changes made between the first scan and the start of the stream
    }
    /// Rescans, unless everything happened inside hidden folders. Those aren't scanned, and some are busy:
    /// a project on the Desktop changes its .git folder all the time.
    private func treeChanged(_ changed: [String]) {
        let isVisible = changed.contains { path in
            // A path elsewhere means that macOS lost track, so anything may have changed
            guard let top = treeWatcher?.paths.first(where: { path.hasPrefix($0) }) else { return true }
            return !path.dropFirst(top.count).contains("/.")
        }
        if isVisible { scheduleReload() }
    }
    /// Watches the capture folder, so that new screenshots are listed at once. The event stream may cover it too,
    /// but that leads to a full scan, which takes longer. Only the folder itself: an event stream would also
    /// report everything that happens in its subfolders.
    private func watchCapture(_ path: String) {
        guard path != captureWatcher?.path else { return }
        captureWatcher?.source.cancel()
        captureWatcher = nil
        let fd = open(path, O_EVTONLY)
        if fd < 0 { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self, unowned source] in
            guard let self else { return }
            if source.data.isDisjoint(with: [.rename, .delete]) {
                self.addNewCaptures(in: path)
            } else {
                // The folder itself was moved or deleted. Let go of it, so that the next scan watches whatever
                // is at this path by then.
                source.cancel()
                self.captureWatcher = nil
            }
            self.scheduleReload()      // also notices what was removed or renamed
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        captureWatcher = (path, source)
    }
    /// Lists new screenshots right away, without waiting for the full scan that follows. This only looks at the
    /// names in one folder, and only at the files that aren't listed yet, so it is fast even if the Desktop
    /// contains a lot. macOS writes a screenshot to a hidden file first, so what is found here is complete.
    private func addNewCaptures(in path: String) {
        let known = Set(shots.map(\.id))
        arrivalQueue.async {
            // If the folder can't be read, the full scan reports that
            guard let items = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: path, isDirectory: true),
                                                          includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return }
            let new = items.filter { !known.contains($0.path) && imageTypes.contains($0.pathExtension.lowercased()) && isScreenshot($0) }
                .map { Shot(url: $0, date: (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) }
            guard !new.isEmpty else { return }
            DispatchQueue.main.async {
                // Meanwhile it may have been listed by a scan, or moved or trashed by the user
                let added = new.filter { shot in
                    fm.fileExists(atPath: shot.url.path) && !self.shots.contains { isSamePlace($0.url, shot.url) }
                }
                guard !added.isEmpty else { return }
                let now = DispatchTime.now()
                self.arrivals += added.map { ($0, now) }
                let sorted = (self.shots + added).sorted { $0.date > $1.date }
                // As after a scan: what is open is about the selected screenshot, so that has to stay selected
                if self.previewOpen || self.menuOpen || self.movePrompt != nil { self.updateShots { $0 = sorted } }
                else { self.shots = sorted }
            }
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
        do { try action() } catch { showFailure(error.localizedDescription) }
        reload()
    }
    /// Shows in the bar that something worked, and tells VoiceOver. `action` is what its Undo button undoes.
    private func showSuccess(_ text: String, undo action: FileAction? = nil) {
        bar.showResult(text, undo: action)
        announce?(action == nil ? text : text + ". Press Command Z to undo.")
    }
    /// Shows in the bar that something failed. While a move is using the bar, the message goes above the list.
    private func showFailure(_ text: String) {
        if bar.isMoving { actionError = text } else { bar.show(.failed(text)) }
        announce?(text)
    }
    /// Moves a screenshot to the Trash and remembers it for undo.
    func trash(_ url: URL) {
        // Not listed any more means it was already removed, e.g. by a click on an outdated row
        guard let shot = shots.first(where: { $0.url == url }), !refusesBusy(url) else { return }
        attempt {
            var result: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &result)
            // Without the new location it can't be restored from here, only from the Trash itself
            let action = (result as URL?).map { history.record(.trash, from: url, to: $0, date: shot.date) }
            showSuccess("\(url.lastPathComponent) successfully moved to the Trash", undo: action)
            // Update the list now rather than waiting for the rescan
            updateShots { $0.removeAll { $0.id == shot.id } }
        }
    }
    func rename(_ url: URL, to name: String) {
        guard !refusesBusy(url) else { return }
        attempt {
            let target = freeURL(url.deletingLastPathComponent(), name, url.pathExtension, for: url)
            try fm.moveItem(at: url, to: target)
            let date = date(of: url)
            let action = history.record(.rename, from: url, to: target, date: date)
            // The new name can differ from what was typed, if that was taken
            showSuccess("\(url.lastPathComponent) successfully renamed to \(target.lastPathComponent)", undo: action)
            relocate(url, to: Shot(url: target, date: date))
        }
    }
    /// Creates a folder at the top level of the library.
    func createFolder(_ name: String) {
        attempt {
            try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            showSuccess("Folder \(name) successfully created")
        }
    }
    /// Moves a screenshot, showing progress and result in the bar. The folder is created if necessary.
    func move(_ url: URL, to dir: URL) {
        guard !refusesBusy(url) else { return }
        if isSamePlace(url, dir.appendingPathComponent(url.lastPathComponent)) {
            actionError = nil
            showSuccess("\(url.lastPathComponent) is already in \(title(dir))")
            return
        }
        actionError = nil
        history.move(url, to: dir, date: date(of: url))
    }
    /// Undoes the last move, rename or trashing. Returns false when there is nothing to undo.
    func undo() -> Bool {
        guard history.undo() else { return false }
        menuOpen = false      // the menu acts on the selected screenshot, which may change
        actionError = nil
        return true
    }
    /// The Undo button in the bar: undoes the move that the bar is about.
    func undo(_ action: FileAction) {
        menuOpen = false
        movePrompt = nil      // it may be about this very screenshot
        actionError = nil
        history.undo(action)
    }

    private func date(of url: URL) -> Date { shots.first { isSamePlace($0.url, url) }?.date ?? .distantPast }
    /// A file on its way to another disk can't be used for anything else until it is there.
    private func refusesBusy(_ url: URL) -> Bool {
        guard history.isBusy(url) else { return false }
        actionError = "\(url.lastPathComponent) is still being moved."
        return true
    }
    /// Updates the list at once after a move, rather than waiting for the rescan.
    private func relocate(_ old: URL, to shot: Shot) {
        if let i = shots.firstIndex(where: { isSamePlace($0.url, old) }), let image = cache.object(forKey: shots[i].thumbnailKey) {
            cache.setObject(image, forKey: shot.thumbnailKey)
        }
        updateShots { list in
            // The folder watcher may have listed it at its new place already. Don't list it twice.
            if !isSamePlace(old, shot.url), list.contains(where: { isSamePlace($0.url, old) }) {
                list.removeAll { isSamePlace($0.url, shot.url) }
            }
            if let i = list.firstIndex(where: { isSamePlace($0.url, old) }) { list[i] = shot }
            else if !list.contains(where: { isSamePlace($0.url, shot.url) }) {
                list.insert(shot, at: list.firstIndex { $0.date < shot.date } ?? list.endIndex)
            }
        }
    }
    /// Name of a folder for messages: "Work › Receipts".
    private func title(_ dir: URL) -> String {
        folders.first { isSamePlace($0.url, dir) }?.title
            ?? [root, desktop].enumerated().compactMap { i, top in
                // Not scanned yet, such as a folder that was just created
                guard dir.path.hasPrefix(top.path + "/") else { return nil }
                let names = dir.path.dropFirst(top.path.count + 1).split(separator: "/").map(String.init)
                return Folder(url: dir, place: i == 0 ? .library : .desktop, path: names).title
            }.first
            ?? dir.lastPathComponent
    }

    /// Shows in the bar, in the list and to VoiceOver how a move or an undo is going.
    private func handle(_ event: FileHistory.Event) {
        switch event {
        case .started: bar.show(.moving(nil))
        case .progress(let fraction): bar.showProgress(fraction)
        case .finished(let action, let isUndo, let old, .success(let url), _):
            let shot = Shot(url: url, date: action.date)
            relocate(old, to: shot)
            // Highlight what came back, unless it is hidden by the folder or search, or an open menu needs the selection
            if isUndo, !menuOpen, movePrompt == nil, let i = visible.firstIndex(where: { isSamePlace($0.url, shot.url) }) { selected = i }
            let text = isUndo ? undoneText(action, url)
                : "\(url.lastPathComponent) successfully moved to \(title(url.deletingLastPathComponent()))"
            bar.show(.done(text, undo: isUndo ? nil : action))
            announce?(isUndo ? text : text + ". Press Command Z to undo.")
            reload()
        case .finished(let action, let isUndo, let old, .failure(let error), let more):
            var text = error.localizedDescription
            switch error {
            case MoveError.gone where isUndo && action.kind == .trash: text = "Can't undo: \(action.from.lastPathComponent) is no longer in the Trash."
            case MoveError.gone: text = "Can't \(isUndo ? "undo" : "move"): \(old.lastPathComponent) was moved or deleted outside 1Shot."
            case MoveError.cancelled: text = "Cancelled: \(old.lastPathComponent) was not moved."
            default: if isUndo { text = "Can't undo: " + text }
            }
            bar.show(.failed(text))
            if more { actionError = text }      // the next move is about to take over the bar
            announce?(text)
            reload()
        }
    }
    private func undoneText(_ action: FileAction, _ url: URL) -> String {
        let name = url.lastPathComponent, dir = url.deletingLastPathComponent(), old = action.from.deletingLastPathComponent()
        if !isSamePlace(url, old.appendingPathComponent(name)) { return "\(title(old)) no longer exists, so \(name) was put in \(title(dir))" }
        switch action.kind {
        case .move: return "\(name) moved back to \(title(dir))"
        case .rename: return name == action.from.lastPathComponent ? "\(name) has its old name back"
            : "\(action.from.lastPathComponent) is taken, so it is now called \(name)"
        case .trash: return "\(name) restored to \(title(dir))"
        }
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
    /// Opens the move prompt. On macOS 26 it takes the place of the actions menu.
    func askWhereToMove(_ url: URL) {
        movePrompt = MovePrompt(url: url, fromMenu: menuOpen, folders: folders)
        menuOpen = false
    }
    /// Esc: back to where the prompt was opened from.
    func leaveMovePrompt() {
        if movePrompt?.fromMenu == true, current?.url == movePrompt?.url { menuOpen = true }
        movePrompt = nil
    }
    /// Carries out a row of the move prompt.
    func choose(_ row: MovePrompt.Row) {
        guard let url = movePrompt?.url else { return }
        movePrompt = nil
        switch row {
        case .folder(let folder), .create(let folder): move(url, to: folder.url)
        }
    }
    /// Copies the file, for pasting in other apps. Returns false if that failed, which is then shown.
    @discardableResult func copy(_ url: URL) -> Bool {
        actionError = nil
        // Checked first, so that a failure leaves what was on the clipboard alone
        guard fm.fileExists(atPath: url.path) else {
            showFailure("Can't copy \(url.lastPathComponent): it was moved or deleted.")
            return false
        }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([url as NSURL]) else {
            showFailure("\(url.lastPathComponent) couldn't be copied.")
            return false
        }
        showSuccess("\(url.lastPathComponent) successfully copied")
        return true
    }
    /// Opens a screenshot in its usual app. That app appearing is the feedback, so only a failure is shown.
    @discardableResult func openFile(_ url: URL) -> Bool {
        actionError = nil
        if NSWorkspace.shared.open(url) { return true }
        showFailure("\(url.lastPathComponent) couldn't be opened.")
        return false
    }
    /// Selects a screenshot in Finder. As with opening, only a failure is shown.
    func showInFinder(_ url: URL) {
        actionError = nil
        guard fm.fileExists(atPath: url.path) else {
            showFailure("Can't show \(url.lastPathComponent): it was moved or deleted.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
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
        Group {
            if LiquidGlass.isSupported { glassLayout } else { classicLayout }
        }
        // The prompt's text field had the keyboard; give it back to the search field
        .onChange(of: store.movePrompt == nil) { closed in if closed { typing = true } }
    }

    /// macOS 13 to 15: everything on one ordinary window.
    private var classicLayout: some View {
        VStack(alignment: .leading, spacing: LiquidGlass.gap) {
            moveBar
            HStack(spacing: LiquidGlass.gap) {
                VStack(alignment: .leading, spacing: 8) {
                    searchField
                    folderBar
                    results
                }
                .modifier(PaneFrame(sizes: store.panes, pane: .list))
                if store.previewOpen { preview }
            }
            .overlay { if store.movePrompt != nil { clickCatcher } }
            .overlay(alignment: .topTrailing) {
                if let prompt = store.movePrompt {
                    MovePromptView(prompt: prompt, choose: store.choose)
                        .padding(8)
                        .frame(width: MovePromptView.width)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(radius: 12, y: 4)
                        .modifier(BesidePreview(sizes: store.panes, previewOpen: store.previewOpen))
                }
            }
        }
        .padding()
        .onChange(of: store.opened) { _ in typing = true }
    }

    /// macOS 26 and later: separate panes of glass floating over the desktop.
    private var glassLayout: some View {
        VStack(alignment: .leading, spacing: LiquidGlass.gap) {
            moveBar
            glassPanes
        }
        .padding(LiquidGlass.margin)
        .ignoresSafeArea()             // the hidden title bar would otherwise push everything down
        .onChange(of: store.opened) { _ in typing = true }
        // The selected screenshot can vanish while the menu is open (deleted, filtered out)
        .onChange(of: store.current) { shot in if shot == nil { store.menuOpen = false } }
    }

    /// Room for it is made by AppDelegate.resizeForBar.
    @ViewBuilder private var moveBar: some View {
        if store.barOpen {
            MoveBarView(bar: store.bar, undo: store.undo).modifier(AbovePanes(sizes: store.panes, previewOpen: store.previewOpen))
        }
    }

    private var glassPanes: some View {
        GlassGroup {
            // Aligned at the top, because the panes can have different heights
            HStack(alignment: .top, spacing: LiquidGlass.gap) {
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
                    // Keeps room for the folder buttons, which are drawn on top (see below)
                    Text(" ").padding(.vertical, 7).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 8) { results }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .glassPane(in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
                }
                .modifier(PaneFrame(sizes: store.panes, pane: .list))
                if store.previewOpen {
                    preview
                        .glassPane(in: RoundedRectangle(cornerRadius: LiquidGlass.paneRadius, style: .continuous))
                }
            }
        }
        // On top of the panes rather than between them, because panes would bend the image of these buttons
        .overlay(alignment: .topLeading) {
            folderBar
                .padding(.top, LiquidGlass.controlSize + LiquidGlass.gap)
                .modifier(PaneFrame(sizes: store.panes, pane: .list))
        }
        .overlay { if store.menuOpen || store.movePrompt != nil { clickCatcher } }
        .overlay(alignment: .topTrailing) {
            // Stays above the list, where its button was, when the preview is attached on the right
            actionMenu.modifier(BesidePreview(sizes: store.panes, previewOpen: store.previewOpen))
        }
    }

    /// While the menu or the move prompt is open, a click anywhere else only closes it.
    private var clickCatcher: some View {
        Color.clear.contentShape(Rectangle()).onTapGesture { store.menuOpen = false; store.movePrompt = nil }
    }

    @ViewBuilder private var actionMenu: some View {
        if #available(macOS 26.0, *) {
            // The move prompt is the same piece of glass with other contents
            let isOpen = Binding(get: { store.menuOpen || store.movePrompt != nil }, set: { store.menuOpen = $0 })
            GlassActionMenu(isOpen: isOpen, isEnabled: store.current != nil,
                            width: store.movePrompt == nil ? 210 : MovePromptView.width) {
                if let prompt = store.movePrompt { MovePromptView(prompt: prompt, choose: store.choose) }
                else if let shot = store.current { shotActions(shot.url) { store.menuOpen = false } }
            }
        }
    }

    /// The attached preview. Its total size is fixed, so widening the window by the same amount
    /// leaves the list exactly where it was.
    private var preview: some View {
        ScreenshotPreview(shot: store.current, pixels: store.previewPixels) { store.previewOpen = false }
            .padding(LiquidGlass.isSupported ? 12 : 0)     // the glass pane's padding, part of its size
            .modifier(PaneFrame(sizes: store.panes, pane: .preview))
    }

    private var searchField: some View {
        TextField("Search screenshots", text: $store.search)
            .textFieldStyle(.plain).font(.title)
            .focused($typing)
            .onChange(of: store.search) { _ in store.selected = 0 }
    }

    private var folderBar: some View {
        // Its own group: glass is drawn by the nearest group, and the one around the panes would draw these
        // buttons outside the clipped area, across the preview
        GlassGroup {
            ScrollView(.horizontal) {
                HStack {
                    chip("All", nil)
                    // Top level of the library only, or the bar would become endless. Each one also shows its subfolders' screenshots.
                    ForEach(store.folders.filter { $0.place == .library && $0.path.count == 1 }) { chip($0.name, $0.url) }
                    Button("+ Folder") {
                        if let n = ask("New folder name", "") {
                            store.createFolder(n)
                        }
                    }
                    .folderChip(selected: false)
                }
                .background(OverlayScrollBars())
            }
            .unclippedGlass()
        }
        .clippedSideways()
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
                .background(FileDragArea())     // dragging a row at once drags its file, not the window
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
        Text("↑↓ select   ↩ open   ⌘↩ copy   ⌘Z undo   esc close").font(.caption).foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)   // wraps in a narrow list instead of being cut off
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
                // In a narrow list the name continues on the next line. It is never shortened to "Screensh…"
                // or drawn smaller; the row grows instead.
                Text(url.lastPathComponent).fixedSize(horizontal: false, vertical: true)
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
            TapGesture(count: 2).onEnded { store.openFile(url) }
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
        Button("Open") { done(); store.openFile(url) }
        Button("Copy") { done(); store.copy(url) }
        Button("Rename…") {
            done()
            if let n = ask("Rename screenshot", url.deletingPathExtension().lastPathComponent),
               n != url.deletingPathExtension().lastPathComponent {
                store.rename(url, to: n)
            }
        }
        Button("Move to…") { store.askWhereToMove(url) }     // no done(): the prompt replaces the menu
        Button("Show in Finder") { done(); store.showInFinder(url) }
        Button("Move to Trash") { done(); store.trash(url) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = Store()
    var panel: NSPanel!
    var status: NSStatusItem!
    private var instantItem: NSMenuItem!
    var hotKey: EventHotKeyRef?
    /// How the panel was changed to fit the preview, so closing it can undo exactly that.
    /// `listWidth` is the list's width before and after, which only differ if it had to make room.
    /// `shift` leads back to the old position, and `corner` is the top left corner right after opening.
    /// The corner doesn't count the green bar, which may come and go in the meantime.
    private var previewResize: (listWidth: (before: CGFloat, after: CGFloat), shift: CGVector, corner: CGPoint)?
    /// How far the panel moved down because there was no room above it for the bar, and its top after that.
    private var barShift: (distance: CGFloat, top: CGFloat)?
    /// Hides the panel shortly after copying with the keyboard (see hideAfterMessage).
    private var hiding: DispatchWorkItem?
    private var barSpace: CGFloat { store.barOpen ? PaneGeometry.barSpace : 0 }

    func applicationDidFinishLaunching(_ note: Notification) {
        do { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { store.error = error.localizedDescription }

        // A floating, title-less panel that behaves like Spotlight
        // Not .resizable: the panes have their own resize handles (see PaneResizing.swift)
        // It can be moved by dragging any part of it (see WindowDragging.swift)
        let dragPanel = DragAnywherePanel(contentRect: NSRect(origin: .zero, size: PaneGeometry.windowSize(store.panes.value, previewOpen: false, barOpen: false)),
                                          styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
        dragPanel.rowsAreCovered = { [weak store] in store.map { $0.menuOpen || $0.movePrompt != nil } ?? false }
        panel = dragPanel
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        LiquidGlass.prepare(panel)
        // The interface, with the resize handles on top of it
        let content = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        let host = NSHostingView(rootView: Launcher(store: store)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        host.sizingOptions = []        // we size the window ourselves
        let handles = ResizeOverlay(store: store)
        handles.onEnd = { [weak self] pane, edges in self?.didResize(pane, edges) }
        for view in [host, handles] {
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        panel.contentView = content
        store.onPreviewToggle = { [weak self] open in self?.resizeForPreview(open) }
        store.onBarToggle = { [weak self] open in self?.resizeForBar(open) }
        store.bar.isPanelVisible = { [weak self] in self?.panel.isVisible == true }
        store.announce = { [weak self] text in
            guard let panel = self?.panel else { return }
            NSAccessibility.post(element: panel, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        store.previewMovesPanel = { [weak self] in
            guard let self, let layout = self.previewLayout() else { return false }
            return layout.frame.minX != self.panel.frame.minX || layout.frame.maxY != self.panel.frame.maxY
        }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "📸"
        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide (⌃⌥S)", action: #selector(toggle), keyEquivalent: "")
        let login = menu.addItem(withTitle: "Start at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        // Turns off the floating thumbnail of macOS, which delays screenshots (see InstantScreenshots.swift)
        // A failure is only logged: the menu then shows that it is off, and choosing it there says why
        do { try InstantScreenshots.turnOnAtFirstLaunch() } catch { NSLog("1Shot: %@", error.localizedDescription) }
        instantItem = menu.addItem(withTitle: "Show Screenshots Instantly", action: #selector(toggleInstant(_:)), keyEquivalent: "")
        instantItem.toolTip = "Turns off the floating thumbnail that macOS shows after a screenshot. Screenshots are only saved once that is gone."
        menu.delegate = self      // updates the check mark
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu

        // Keyboard control while the panel is focused
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            let s = self.store
            if let prompt = s.movePrompt { return self.handleKey(event, in: prompt) }
            // Cmd-Z, compared by character because Z sits elsewhere on some keyboard layouts.
            // Caps Lock is ignored; Shift-Cmd-Z (redo) is not ours.
            if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               event.characters?.lowercased() == "z" {
                if event.isARepeat { return nil }        // holding the keys undoes only one
                return s.undo() ? nil : event       // nothing to undo: let the system handle it
            }
            switch Int(event.keyCode) {
            case kVK_DownArrow: s.selected = min(s.selected + 1, max(s.visible.count - 1, 0))
            case kVK_UpArrow: s.selected = max(s.selected - 1, 0)
            case kVK_Escape:
                if s.menuOpen { s.menuOpen = false }                  // close the menu first
                else if s.previewOpen { s.previewOpen = false }       // then the preview
                else { self.panel.orderOut(nil) }
            case kVK_Return:
                // Return held down in the move prompt must not go on to open a screenshot
                guard !event.isARepeat, let url = s.current?.url else { return nil }
                // After a failure the panel stays, so that the message can be read
                if event.modifierFlags.contains(.command) { if s.copy(url) { self.hideAfterMessage() } }
                else if s.openFile(url) {
                    (self.panel as? DragAnywherePanel)?.stayAwayFromPreviousApp()
                    self.panel.orderOut(nil)
                }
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

    /// Keys while the move prompt is open. Returns the event if the text field should get it.
    private func handleKey(_ event: NSEvent, in prompt: MovePrompt) -> NSEvent? {
        let editor = panel.firstResponder as? NSTextView
        // Input methods, such as for Japanese, use these same keys to pick characters
        if editor?.hasMarkedText() == true { return event }
        // Undoes typing here, not a file operation. The app has no Edit menu that would do this.
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.characters?.lowercased() == "z" {
            if let undo = editor?.undoManager, undo.canUndo { undo.undo() }
            return nil
        }
        switch Int(event.keyCode) {
        case kVK_DownArrow: prompt.moveSelection(1)
        case kVK_UpArrow: prompt.moveSelection(-1)
        case kVK_Escape: store.leaveMovePrompt()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if event.isARepeat { break }
            if let row = prompt.selectedRow { store.choose(row) } else { NSSound.beep() }
        case kVK_Tab: break      // would move the keyboard to a control behind the prompt
        default: return event
        }
        return nil
    }
    /// Hides the panel, but leaves it on screen just long enough to read the message in the bar. The keyboard goes
    /// back to the other app at once, so the user can paste without waiting.
    private func hideAfterMessage() {
        hiding?.cancel()
        panel.orderOut(nil)              // gives up the keyboard
        panel.orderFrontRegardless()     // visible again, but without the keyboard
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hiding = nil
            // Clicking in the panel means that the user wants to go on with it
            if !self.panel.isKeyWindow { self.panel.orderOut(nil) }
        }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }
    @objc func toggle() {
        // A panel that is about to hide counts as hidden, so the shortcut opens it again
        let isHiding = hiding != nil && !panel.isKeyWindow
        hiding?.cancel()
        hiding = nil
        if panel.isVisible, !isHiding { panel.orderOut(nil); return }
        store.search = ""
        store.selected = 0
        store.menuOpen = false
        store.movePrompt = nil
        store.previewOpen = false // before centering, as it changes the panel's width
        store.actionError = nil   // don't greet the user with an old failure
        store.reload()            // also picks up a changed save location
        store.bar.panelOpened()
        barShift = nil            // it is centered below
        fitListToScreen()         // the panel may have been enlarged on a bigger display
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        DispatchQueue.main.async { self.store.opened += 1 }   // focus the search field
    }
    /// How far the panel may reach. The glass window has a transparent margin, which may hang over the screen edge.
    private func screenEdges() -> (left: CGFloat, right: CGFloat)? {
        guard let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        return (screen.minX - PaneGeometry.overhang, screen.maxX + PaneGeometry.overhang)
    }
    /// Shrinks the list if it is larger than the screen, which happens after unplugging a display.
    private func fitListToScreen() {
        guard let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let insets = PaneGeometry.insets, smallest = PaneGeometry.minSize(.list)
        var sizes = store.panes.value
        sizes.list.width = max(min(sizes.list.width, screen.width + 2 * PaneGeometry.overhang - insets.left - insets.right), smallest.width)
        sizes.list.height = max(min(sizes.list.height, screen.height - insets.top - insets.bottom), smallest.height)
        guard sizes != store.panes.value else { return }
        store.panes.value = sizes
        panel.setFrame(NSRect(origin: panel.frame.origin, size: PaneGeometry.windowSize(sizes, previewOpen: false, barOpen: store.barOpen)), display: true)
    }
    /// Sizes and window frame for opening the preview next to the list.
    private func previewLayout() -> (sizes: PaneSizes.Value, frame: NSRect)? {
        guard let (left, right) = screenEdges(), let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let panes = store.panes, insets = PaneGeometry.insets, above = PaneGeometry.topInset(barOpen: store.barOpen)
        var sizes = panes.value, frame = panel.frame, top = frame.maxY
        if let width = panes.preferredPreviewWidth {
            // A width the user chose is kept, even if the panel has to move left for it. Only the screen limits it.
            let available = right - left - insets.left - insets.right - sizes.list.width - LiquidGlass.gap
            sizes.preview.width = max(min(width, available), PreviewLayout.minWidth).rounded(.down)
        } else {
            // Prefer a narrower preview over moving the panel, which would pull the list from under the pointer
            let room = right - frame.maxX - LiquidGlass.gap
            sizes.preview.width = min(max(room, PreviewLayout.minWidth), PreviewLayout.idealWidth).rounded(.down)
        }
        sizes.preview.height = sizes.list.height
        // As tall as the user last made it; the panel moves up if that doesn't fit below its top
        if LiquidGlass.isSupported, let height = panes.preferredPreviewHeight {
            sizes.preview.height = max(min(height, screen.height - above), PaneGeometry.minSize(.preview).height).rounded(.down)
            let needed = screen.minY + above + sizes.preview.height
            if needed > top { top = min(needed.rounded(.up), max(screen.maxY, top)) }
        }
        // If it doesn't fit, move left; on a very small screen the list gives up some width
        let excess = PaneGeometry.windowSize(sizes, previewOpen: true, barOpen: store.barOpen).width - (right - left)
        if excess > 0 { sizes.list.width = max(sizes.list.width - excess, PaneGeometry.minSize(.list).width).rounded(.down) }
        frame.size = PaneGeometry.windowSize(sizes, previewOpen: true, barOpen: store.barOpen)
        if frame.maxX > right { frame.origin.x = max(right - frame.width, left) }
        frame.origin.y = top - frame.height      // the height follows the tallest pane
        return (sizes, frame)
    }
    /// Makes room for the preview, or takes that space away again.
    private func resizeForPreview(_ open: Bool) {
        let old = panel.frame, panes = store.panes
        if open {
            guard let (sizes, frame) = previewLayout() else { return }
            previewResize = ((panes.value.list.width, sizes.list.width),
                             CGVector(dx: old.minX - frame.minX, dy: old.maxY - frame.maxY),
                             CGPoint(x: frame.minX, y: frame.maxY - barSpace))
            panes.value = sizes
            panel.setFrame(frame, display: true)
            updatePreviewPixels()
        } else {
            var sizes = panes.value, frame = old, top = old.maxY
            // Give the list back what it gave up, unless the user has resized it since
            if let change = previewResize, sizes.list.width == change.listWidth.after { sizes.list.width = change.listWidth.before }
            frame.size = PaneGeometry.windowSize(sizes, previewOpen: false, barOpen: store.barOpen)
            // Move back only if the user hasn't moved the window in the meantime
            if let change = previewResize, old.minX == change.corner.x, top - barSpace == change.corner.y {
                frame.origin.x += change.shift.dx
                top += change.shift.dy
                // The list may have been widened since, and must not end up beyond the screen edge
                if let (_, right) = screenEdges(), frame.maxX > right { frame.origin.x = max(right - frame.width, change.corner.x) }
            }
            previewResize = nil
            frame.origin.y = top - frame.height      // the top stays in place
            panes.value = sizes
            panel.setFrame(frame, display: true)
        }
    }
    /// Makes room for the bar above the panes, or takes it away again. The panes stay where they are, unless the
    /// panel is so close to the top of the screen that the bar doesn't fit there.
    private func resizeForBar(_ open: Bool) {
        var frame = panel.frame
        let oldTop = frame.maxY
        frame.size = PaneGeometry.windowSize(store.panes.value, previewOpen: store.previewOpen, barOpen: open)
        if open {
            let highest = max((panel.screen ?? NSScreen.main)?.visibleFrame.maxY ?? .infinity, oldTop)
            let excess = max(frame.maxY - highest, 0)
            frame.origin.y -= excess
            barShift = excess > 0 ? (excess, frame.maxY) : nil
            previewResize?.corner.y -= excess
        } else if let shift = barShift {
            barShift = nil
            if oldTop == shift.top {        // not if the user has moved the panel since
                frame.origin.y += shift.distance
                previewResize?.corner.y += shift.distance
            }
        }
        panel.setFrame(frame, display: true)
    }
    /// Quitting waits until a copy to another disk has been stopped and cleaned up.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        store.stopMoving { sender.reply(toApplicationShouldTerminate: true) } ? .terminateLater : .terminateNow
    }
    /// Called after the user resized a pane. Remembers the preview's size for the next time it opens,
    /// and saves the sizes for the next time the app starts.
    private func didResize(_ pane: Pane, _ edges: ResizeEdges) {
        store.panes.save(pane, edges)
        guard pane == .preview else { return }
        let size = store.panes.value.preview
        // Only what was dragged: the other dimension may have been limited by the screen, not chosen
        if !edges.isDisjoint(with: [.left, .right]) { store.panes.preferredPreviewWidth = size.width }
        if !edges.isDisjoint(with: [.top, .bottom]) { store.panes.preferredPreviewHeight = size.height }
        updatePreviewPixels()
    }
    /// Lets the preview load a sharper image if it has become larger.
    private func updatePreviewPixels() {
        let size = store.panes.value.preview
        store.previewPixels = max(size.width, size.height) * panel.backingScaleFactor
    }
    @objc func toggleLogin(_ item: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { store.error = error.localizedDescription }
        item.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
    /// The thumbnail can also be turned on or off in macOS itself, so look it up each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        instantItem.state = InstantScreenshots.isOn ? .on : .off
    }
    @objc func toggleInstant(_ item: NSMenuItem) {
        do { try InstantScreenshots.set(!InstantScreenshots.isOn) }
        catch {
            // The panel may be closed, so a message in there could go unnoticed
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
    }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
