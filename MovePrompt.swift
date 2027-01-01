// The move prompt: type where a screenshot should go, e.g. "Receipts within Work".
//
// How it works
// - FolderSearch finds folders by name. It is plain text comparison: instant, and it touches no files.
// - MovePrompt holds what was typed and which row is highlighted. AppDelegate's key monitor drives it,
//   because the arrows, Return and Esc normally belong to the screenshot list.
// - MovePromptView shows it. On macOS 26 it takes the place of the actions menu, on the same piece of glass.
//
// It never guesses: a row is only highlighted in advance if it is the single best match. Otherwise
// Return does nothing until the user has chosen a row.
import AppKit
import SwiftUI

/// Finds folders by name. Has no state.
enum FolderSearch {
    private static let separators: Set<String> = ["within", "inside", "in"]

    struct Result {
        var folders: [Folder] = []      // best match first
        var hasSingleBest = false
    }

    static func search(_ text: String, in folders: [Folder]) -> Result {
        let words = words(text)
        let result = matches(readings(words), isPath: isPath(text), in: folders)
        // Halfway through typing "Receipts within Work": keep showing Receipts, but don't highlight it yet
        if result.folders.isEmpty, words.count > 1, let last = words.last.map(fold),
           separators.contains(where: { $0.hasPrefix(last) }) {
            return Result(folders: matches(readings(Array(words.dropLast())), isPath: isPath(text), in: folders).folders)
        }
        return result
    }

    /// Folders that could be created for this text, in the library or on the Desktop. Meant for when nothing matches.
    static func newFolders(_ text: String, in folders: [Folder]) -> [Folder] {
        let all = readings(words(text))
        var found: [Folder] = []
        // "Receipts in Work" as a place inside a folder, and as a literal name
        for reading in [all.last, all.first].compactMap({ $0 }) {
            let names = reading.map { $0.replacingOccurrences(of: ":", with: "-") }   // not allowed in file names
            // A leading dot would make the folder hidden, and ".." would lead somewhere else
            guard !names.isEmpty, !names.contains(where: { $0.hasPrefix(".") }) else { continue }
            for folder in places(for: names, in: folders) where !found.contains(folder) { found.append(folder) }
        }
        return found
    }

    /// Puts new folders inside the existing folder that was named, wherever that is. Otherwise in the library.
    private static func places(for names: [String], in folders: [Folder]) -> [Folder] {
        for count in stride(from: names.count - 1, to: 0, by: -1) {
            let parent = names.prefix(count).map(fold)
            let existing = folders.filter { rank(parent, $0.searchPath, isPath: true) == 0 }
            if !existing.isEmpty {
                return shallowestFirst(existing).prefix(3).map { names.dropFirst(count).reduce($0) { $0.subfolder($1) } }
            }
        }
        return folders.filter { $0.place == .library && $0.path.isEmpty }.map { names.reduce($0) { $0.subfolder($1) } }
    }

    private static func shallowestFirst(_ folders: [Folder]) -> [Folder] {
        folders.enumerated().sorted { ($0.element.path.count, $0.offset) < ($1.element.path.count, $1.offset) }.map(\.element)
    }

    // MARK: Understanding the text

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
    private static func isPath(_ text: String) -> Bool { text.contains { $0 == "/" || $0 == "›" } }

    /// Ignores upper and lower case and accents.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Every way to read the text, each as folder names from the outside in. The first takes it literally and
    /// the last splits at every "in", because a folder may well be called "Made in China".
    private static func readings(_ words: [String]) -> [[String]] {
        guard words.count > 0 else { return [] }
        // At most 4 separators, which gives 16 readings
        let positions = Array(words.indices.dropFirst().dropLast().filter { separators.contains(fold(words[$0])) }.prefix(4))
        return (0..<(1 << positions.count)).compactMap { choice in
            var chunks: [[String]] = [[]]
            for (i, word) in words.enumerated() {
                if let n = positions.firstIndex(of: i), choice & (1 << n) != 0 { chunks.append([]) }
                else { chunks[chunks.count - 1].append(word) }
            }
            // "X in Y" names the inner folder first, "Y/X" the outer one
            let names = chunks.reversed().flatMap { chunk in
                chunk.joined(separator: " ").split { $0 == "/" || $0 == "›" }
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            return names.isEmpty || chunks.contains([]) ? nil : names
        }
    }

    // MARK: Comparing

    private static func matches(_ readings: [[String]], isPath: Bool, in folders: [Folder]) -> Result {
        let wanted = readings.map { $0.map(fold) }
        var ranked: [(rank: Int, order: Int, folder: Folder)] = []
        for (order, folder) in folders.enumerated() {
            if let best = wanted.compactMap({ rank($0, folder.searchPath, isPath: isPath) }).min() { ranked.append((best, order, folder)) }
        }
        // Equally good: those near the top first, as the deepest ones are mostly parts of some project
        ranked.sort { ($0.rank, $0.folder.path.count, $0.order) < ($1.rank, $1.folder.path.count, $1.order) }
        let isSingle = ranked.count == 1 || (ranked.count > 1 && ranked[0].rank < ranked[1].rank)
        return Result(folders: ranked.map(\.folder), hasSingleBest: isSingle)
    }

    /// How well a folder fits the names; 0 is best, nil is no match. The last name must be the folder itself,
    /// the others any of the folders around it, in the same order.
    private static func rank(_ names: [String], _ path: [String], isPath: Bool) -> Int? {
        guard let last = names.last, let own = tier(last, path[path.count - 1]) else { return nil }
        func around(_ n: Int, _ end: Int) -> Int? {     // names[...n] within path[..<end]
            guard n >= 0 else { return 0 }
            var best: Int?
            for i in stride(from: end - 1, through: 0, by: -1) {
                guard let here = tier(names[n], path[i]), let rest = around(n - 1, i) else { continue }
                // In "Work/Receipts", a Receipts directly inside Work comes before one that is deeper
                let gap = isPath && i < end - 1 ? 1 : 0
                best = min(best ?? .max, max(here * 10 + gap, rest))
            }
            return best
        }
        return around(names.count - 2, path.count - 1).map { own * 100 + $0 }
    }

    /// 0: the same name, 1: starts with it, 2: one of its words does, 3: contains it.
    private static func tier(_ wanted: String, _ name: String) -> Int? {
        if name == wanted { return 0 }
        if name.hasPrefix(wanted) { return 1 }
        if name.contains(" " + wanted) { return 2 }
        return name.contains(wanted) ? 3 : nil
    }
}

/// An open move prompt. Exists only while it is on screen.
final class MovePrompt: ObservableObject {
    enum Row: Identifiable, Equatable {
        case folder(Folder)
        case create(Folder)         // does not exist yet
        var id: String {
            switch self {
            case .folder(let folder): return "folder " + folder.id
            case .create(let folder): return "create " + folder.id
            }
        }
    }
    let url: URL            // the screenshot to move
    let fromMenu: Bool      // Esc then leads back to the actions menu
    @Published var text = "" { didSet { if text != oldValue { update() } } }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var selected: Int?
    @Published private(set) var noMatch = false
    private var folders: [Folder]

    init(url: URL, fromMenu: Bool, folders: [Folder]) {
        self.url = url
        self.fromMenu = fromMenu
        self.folders = folders
        update()
    }

    private func update() {
        // The Desktop can hold thousands of folders. Without a search, only its top level is listed.
        let all = folders.filter { $0.place == .library || $0.path.count < 2 }.map(Row.folder)
        selected = nil
        noMatch = false
        if text.allSatisfy(\.isWhitespace) { rows = all; return }
        let result = FolderSearch.search(text, in: folders)
        if result.folders.isEmpty {
            noMatch = true
            rows = FolderSearch.newFolders(text, in: folders).map(Row.create) + all
        } else {
            rows = result.folders.map(Row.folder)
            if result.hasSingleBest { selected = 0 }
        }
    }

    /// Takes over the result of a rescan, keeping the same row highlighted.
    func refresh(_ new: [Folder]) {
        guard new != folders else { return }
        let before = selected.map { rows[$0].id }
        folders = new
        update()
        // If that row is gone, highlight nothing: Return must not hit a folder the user didn't see selected
        selected = before.flatMap { id in rows.firstIndex { $0.id == id } }
    }

    func moveSelection(_ step: Int) {
        guard !rows.isEmpty else { return }
        guard let selected else { self.selected = step > 0 ? 0 : rows.count - 1; return }
        self.selected = min(max(selected + step, 0), rows.count - 1)
    }

    var selectedRow: Row? { selected.map { rows[$0] } }
    func isCurrent(_ folder: Folder) -> Bool { url.deletingLastPathComponent().path == folder.url.path }
}

struct MovePromptView: View {
    static let width: CGFloat = 320     // fits the narrowest list
    @ObservedObject var prompt: MovePrompt
    let choose: (MovePrompt.Row) -> Void
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Move \(prompt.url.lastPathComponent)").font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Where should this go?", text: $prompt.text)
                .textFieldStyle(.plain).font(.title3)
                .focused($typing)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if prompt.noMatch {
                            Text("No folder matches. Create one, or choose from the list.")
                                .font(.caption).foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12).padding(.vertical, 4)
                        }
                        ForEach(Array(prompt.rows.enumerated()), id: \.element.id) { i, item in row(i, item) }
                    }
                    .background(OverlayScrollBars())
                }
                .onChange(of: prompt.selected) { i in
                    if let i, prompt.rows.indices.contains(i) { proxy.scrollTo(prompt.rows[i].id) }
                }
            }
            .frame(height: 170)     // fixed, so the pane doesn't jump with every letter; fits the smallest window
            Text(prompt.selected == nil ? "↑↓ choose a folder   esc back" : "↑↓ choose   ↩ move   esc back")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(8)
        // Once the field is in the window; before that, focusing it has no effect
        .onAppear { DispatchQueue.main.async { typing = true } }
        // Every prompt is a new view. Otherwise one opened while the last is still animating shut would reuse
        // that view, and never get the keyboard.
        .id(ObjectIdentifier(prompt))
    }

    private func row(_ i: Int, _ item: MovePrompt.Row) -> some View {
        Button { choose(item) } label: {
            HStack(alignment: .firstTextBaseline) {
                switch item {
                case .folder(let folder):
                    Text(folder.title)
                        .fixedSize(horizontal: false, vertical: true)   // long paths wrap instead of being cut off
                    if prompt.isCurrent(folder) {
                        Spacer()
                        Text("Already here").font(.caption).foregroundColor(.secondary).fixedSize()
                    }
                case .create(let folder):
                    Image(systemName: "folder.badge.plus")
                    Text("Create \(folder.title)").fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .buttonStyle(GlassMenuItemStyle())
        .background(Color.accentColor.opacity(i == prompt.selected ? 0.25 : 0),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityAddTraits(i == prompt.selected ? .isSelected : [])
    }
}
