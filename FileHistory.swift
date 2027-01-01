// Moving files, and one shared undo history for moves, renames and trashing.
//
// How it works
// - FileHistory remembers every action in the order in which the user started it. Cmd-Z undoes the newest.
// - Actions on the same file share one TrackedFile, which knows where that file is now. So when an undo has to
//   put a file somewhere else (its old name is taken, its old folder is gone), older actions still find it.
// - Moves and undos run one at a time, off the main thread, because the file may have to go to another disk.
//   Everything else here happens on the main thread.
// - FileMover does the actual work. Between disks it copies to a hidden file first, so a half-finished copy is
//   never listed, and it only deletes the original once the copy is complete.
import Foundation

enum MoveError: LocalizedError {
    case gone, cancelled
    case failed(file: String, reason: String)
    var errorDescription: String? {
        switch self {
        case .gone: return "The file was moved or deleted outside 1Shot."
        case .cancelled: return "The move was cancelled."
        case .failed(let file, let reason): return "\(file) couldn't be moved: \(reason)."
        }
    }
}

/// Recognizes a file, so that undo never touches another one that has taken its place.
struct FileMark {
    private let number: UInt64
    private let created: timespec

    enum Lookup { case found(FileMark), missing, unknown }
    /// `unknown` means that macOS won't say, e.g. because of privacy settings. That is not the same as gone.
    static func look(_ url: URL) -> Lookup {
        var info = stat()
        if lstat(url.path, &info) == 0 { return .found(FileMark(number: info.st_ino, created: info.st_birthtimespec)) }
        return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown
    }
    static func of(_ url: URL) -> FileMark? {
        if case .found(let mark) = look(url) { return mark }
        return nil
    }
    /// Either is enough: many apps save an edited image as a new file, but keep its creation date.
    func matches(_ other: FileMark) -> Bool {
        number == other.number || (created.tv_sec == other.created.tv_sec && created.tv_nsec == other.created.tv_nsec)
    }
}

/// Tells a running copy to stop. Thread-safe.
final class Cancellation {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}

// MARK: - Moving

/// Moves single files. Has no state, and may be used on any thread.
enum FileMover {
    /// Moves a file and returns where it ended up: the name gets a number if it is taken.
    /// `progress` (0 to 1) is only called if the file goes to another disk.
    static func move(_ source: URL, to dir: URL, as name: URL, cancel: Cancellation, progress: (Double) -> Void) throws -> URL {
        do {
            let target = freeURL(dir, name.deletingPathExtension().lastPathComponent, name.pathExtension, for: source)
            if cancel.isCancelled { throw MoveError.cancelled }
            if isOnAnotherDisk(source, dir) {
                try copyAndDelete(source, to: target, cancel: cancel, progress: progress)
            } else {
                try fm.moveItem(at: source, to: target)
            }
            return target
        } catch {
            if case .missing = FileMark.look(source) { throw MoveError.gone }
            throw error
        }
    }

    private static func isOnAnotherDisk(_ file: URL, _ dir: URL) -> Bool {
        var a = stat(), b = stat()
        guard lstat(file.path, &a) == 0, stat(dir.path, &b) == 0 else { return false }
        return a.st_dev != b.st_dev
    }

    private static func copyAndDelete(_ source: URL, to target: URL, cancel: Cancellation, progress: (Double) -> Void) throws {
        let name = source.lastPathComponent
        func check(_ succeeded: Bool) throws {
            if succeeded { return }
            let code = errno
            throw cancel.isCancelled ? MoveError.cancelled : MoveError.failed(file: name, reason: String(cString: strerror(code)))
        }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".1Shot-\(UUID().uuidString)")
        var isFinished = false
        defer { if !isFinished { try? fm.removeItem(at: temporary) } }

        try copy(source, to: temporary, cancel: cancel, progress: progress, check: check)
        // Copying doesn't keep the creation date, which decides the screenshot's place in the list
        let dates = try fm.attributesOfItem(atPath: source.path).filter { $0.key == .creationDate || $0.key == .modificationDate }
        try fm.setAttributes(dates, ofItemAtPath: temporary.path)
        // Wait until the disk really has it: the original is about to be deleted
        let file = open(temporary.path, O_RDONLY)
        try check(file >= 0)
        let isStored = fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0
        let code = errno
        close(file)
        errno = code
        try check(isStored)

        if cancel.isCancelled { throw MoveError.cancelled }
        try fm.moveItem(at: temporary, to: target)
        isFinished = true
        do { try fm.removeItem(at: source) } catch {
            // The original can't be deleted, so this can't be a move. Don't leave two of them.
            try? fm.removeItem(at: target)
            throw error
        }
    }

    /// Copies with Apple's copyfile, which keeps the tag that marks a file as a screenshot and reports its progress.
    private static func copy(_ source: URL, to target: URL, cancel: Cancellation, progress: (Double) -> Void,
                             check: (Bool) throws -> Void) throws {
        var info = stat()
        try check(lstat(source.path, &info) == 0)
        try withoutActuallyEscaping(progress) { progress in
            let context = CopyContext(total: Double(max(info.st_size, 1)), cancel: cancel, progress: progress)
            let state = copyfile_state_alloc()
            defer { copyfile_state_free(state) }
            let callback: copyfile_callback_t = { what, stage, state, _, _, context in
                guard let context else { return COPYFILE_CONTINUE }
                let copy = Unmanaged<CopyContext>.fromOpaque(context).takeUnretainedValue()
                if copy.cancel.isCancelled { return COPYFILE_QUIT }
                if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                    var copied: off_t = 0
                    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    copy.report(Double(copied))
                }
                // For an error, this makes copyfile stop and return it
                return stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
            }
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
            progress(0)
            let flags = COPYFILE_ACL | COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW
            let result = withExtendedLifetime(context) { copyfile(source.path, target.path, state, copyfile_flags_t(flags)) }
            try check(result == 0)
        }
    }

    private final class CopyContext {
        let total: Double
        let cancel: Cancellation
        let progress: (Double) -> Void
        private var last = 0.0
        init(total: Double, cancel: Cancellation, progress: @escaping (Double) -> Void) {
            self.total = total; self.cancel = cancel; self.progress = progress
        }
        /// Only whole percents, so a large file doesn't flood the main thread.
        func report(_ copied: Double) {
            let fraction = min(copied / total, 1)
            guard fraction - last >= 0.01 else { return }
            last = fraction
            progress(fraction)
        }
    }
}

// MARK: - History

/// One file that 1Shot has moved, renamed or trashed, shared by all actions on it.
final class TrackedFile {
    fileprivate(set) var url: URL            // where it is now
    fileprivate var mark: FileMark?          // nil if macOS won't say
    fileprivate init(url: URL) { self.url = url; mark = FileMark.of(url) }
}

/// Something the user did to a file, which Cmd-Z can undo.
final class FileAction {
    enum Kind { case move, rename, trash }
    enum State { case waiting, running, done, undoing }
    let kind: Kind
    let file: TrackedFile
    let from: URL        // where it was before, including its name
    let date: Date       // of the screenshot, which decides its place in the list
    fileprivate(set) var state: State
    fileprivate init(_ kind: Kind, _ file: TrackedFile, from: URL, date: Date, state: State) {
        self.kind = kind; self.file = file; self.from = from; self.date = date; self.state = state
    }
}

/// Used on the main thread only.
final class FileHistory {
    enum Event {
        case started
        case progress(Double)
        /// `old` is where the file was until now. `more` is true if another move or undo follows immediately.
        case finished(FileAction, isUndo: Bool, old: URL, Result<URL, Error>, more: Bool)
    }
    var onEvent: ((Event) -> Void)?

    private struct Job {
        let action: FileAction
        let folder: URL?          // where to move to; nil to undo the action
        let cancel = Cancellation()
    }
    private var actions: [FileAction] = []   // newest last
    private var waiting: [Job] = []
    private var running: Job?
    private var onIdle: (() -> Void)?        // set when the app is about to quit
    private let queue = DispatchQueue(label: "1shot.move", qos: .userInitiated)

    /// Whether this file still has to be moved, or is being moved right now.
    func isBusy(_ url: URL) -> Bool {
        (waiting + [running].compactMap { $0 }).contains { isSamePlace($0.action.file.url, url) }
    }

    /// Remembers something that has already been done. Returns it for the Undo button in the bar.
    func record(_ kind: FileAction.Kind, from: URL, to: URL, date: Date) -> FileAction {
        // The tracked file is still registered at its old place
        let file = actions.last { isSamePlace($0.file.url, from) && $0.file.isProbably(at: to) }?.file ?? TrackedFile(url: to)
        file.url = to
        file.mark = FileMark.of(to)
        let action = FileAction(kind, file, from: from, date: date, state: .done)
        actions.append(action)
        return action
    }

    /// Moves a file into a folder, which is created if necessary.
    func move(_ url: URL, to folder: URL, date: Date) {
        let file = actions.last { isSamePlace($0.file.url, url) && $0.file.isProbably(at: url) }?.file ?? TrackedFile(url: url)
        // Recorded now rather than when it is done, so that the order stays that of the user
        let action = FileAction(.move, file, from: url, date: date, state: .waiting)
        actions.append(action)
        waiting.append(Job(action: action, folder: folder))
        startNext()
    }

    /// Undoes the newest action; one that isn't finished yet is cancelled. Returns false if there is none.
    func undo() -> Bool {
        guard let action = actions.last(where: { $0.state != .undoing }) else { return !actions.isEmpty }
        undo(action)
        return true
    }

    func undo(_ action: FileAction) {
        switch action.state {
        case .undoing: return
        case .waiting:
            waiting.removeAll { $0.action === action }
            actions.removeAll { $0 === action }
        case .running: running?.cancel.cancel()      // if it is too late for that, it is undone afterwards
        case .done:
            // Later actions on the same file have to be undone first
            guard actions.last(where: { $0.file === action.file && $0.state != .undoing }) === action else { return }
            action.state = .undoing
            waiting.append(Job(action: action, folder: nil))
            startNext()
        }
    }

    /// Stops what is running, so that no half-finished copy stays behind, and then calls `done`.
    /// Returns false if nothing was running; `done` is then not called.
    func stop(_ done: @escaping () -> Void) -> Bool {
        waiting = []
        guard let running else { return false }
        onIdle = done
        running.cancel.cancel()
        return true
    }

    private func startNext() {
        guard running == nil, !waiting.isEmpty else { return }
        let job = waiting.removeFirst(), action = job.action, old = action.file.url, mark = action.file.mark
        running = job
        if job.folder != nil { action.state = .running }
        onEvent?(.started)
        queue.async {
            let result = Result { () throws -> URL in
                switch FileMark.look(old) {
                case .missing: throw MoveError.gone
                case .found(let now): if let mark, !mark.matches(now) { throw MoveError.gone }
                case .unknown: break
                }
                var folder = job.folder ?? action.from.deletingLastPathComponent()
                if job.folder != nil {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                } else {
                    var isFolder: ObjCBool = false
                    if !fm.fileExists(atPath: folder.path, isDirectory: &isFolder) || !isFolder.boolValue {
                        // Its folder was deleted or renamed since, so put it in the library instead
                        folder = root
                        try fm.createDirectory(at: root, withIntermediateDirectories: true)
                    }
                }
                return try FileMover.move(old, to: folder, as: action.from, cancel: job.cancel) { fraction in
                    DispatchQueue.main.async { self.onEvent?(.progress(fraction)) }
                }
            }
            let newMark = (try? result.get()).flatMap(FileMark.of)
            DispatchQueue.main.async { self.finish(job, old, result, newMark) }
        }
    }

    private func finish(_ job: Job, _ old: URL, _ result: Result<URL, Error>, _ mark: FileMark?) {
        let action = job.action, isUndo = job.folder == nil
        running = nil
        switch result {
        case .success(let url):
            action.file.url = url
            action.file.mark = mark
            if isUndo { actions.removeAll { $0 === action } } else { action.state = .done }
        case .failure(MoveError.gone):
            // Gone for good: forget everything about this file, so the next Cmd-Z reaches another one
            actions.removeAll { $0.file === action.file }
            waiting.removeAll { $0.action.file === action.file }
        case .failure:
            if isUndo {
                // Still in the history, so Cmd-Z can be tried again. Older ones must wait for it.
                for next in waiting where next.folder == nil { next.action.state = .done }
                waiting.removeAll { $0.folder == nil }
                action.state = .done
            } else {
                actions.removeAll { $0 === action }
            }
        }
        // Cmd-Z was pressed during the move, but the file had already arrived
        if onIdle == nil, !isUndo, job.cancel.isCancelled, action.state == .done {
            action.state = .undoing
            waiting.insert(Job(action: action, folder: nil), at: 0)
        }
        onEvent?(.finished(action, isUndo: isUndo, old: old, result, more: !waiting.isEmpty))
        if let onIdle { onIdle() } else { startNext() }
    }
}

private extension TrackedFile {
    /// Whether the file at this place is the one we know, and not another that took its name.
    func isProbably(at url: URL) -> Bool {
        guard let mark, let now = FileMark.of(url) else { return true }
        return mark.matches(now)
    }
}
