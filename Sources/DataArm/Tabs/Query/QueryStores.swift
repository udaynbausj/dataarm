import Foundation
import DataArmCore

extension Notification.Name {
    /// A statement was added to a connection's history. `object` is the connection id (`UUID`).
    static let dataArmQueryHistoryDidChange = Notification.Name("dataarm.queryHistoryDidChange")
    /// Favourites changed (any connection). `object` is nil.
    static let dataArmSavedQueriesDidChange = Notification.Name("dataarm.savedQueriesDidChange")
    /// A console was saved, renamed, opened, closed or deleted. `object` is the connection id (`UUID`).
    static let dataArmScratchpadsDidChange = Notification.Name("dataarm.scratchpadsDidChange")
}

/// Where consoles keep things on disk: history, favourites, console text and a few settings.
/// With `--store-dir` everything lives in that folder, so test runs never touch the user's files.
@MainActor
enum QueryStores {
    /// The self-test points this at a temporary folder.
    static var directoryOverride: URL?
    static var preferencesOverride: AppPreferences?

    /// Where deleted consoles go. Nil: the Trash. The self-test points it at a folder so it never fills the user's Trash.
    static var trashOverride: URL?

    /// `<store>/consoles`: one folder per connection, one `.sql` file per console.
    nonisolated static func consolesRoot(base: URL) -> URL { base.appendingPathComponent("consoles", isDirectory: true) }

    static var baseDirectory: URL {
        directoryOverride ?? AppServices.shared?.options.storeDirectory ?? ConnectionStore.defaultDirectory
    }

    private static var _saved: SavedQueries?
    private static var histories: [UUID: QueryHistory] = [:]
    private static var scratchpadStores: [UUID: ScratchpadStore] = [:]

    /// One instance for the whole app, so two tabs never write the file over each other.
    static var savedQueries: SavedQueries {
        if let s = _saved { return s }
        let s = SavedQueries(directory: baseDirectory)
        _saved = s
        return s
    }

    static func history(for connectionID: UUID) -> QueryHistory {
        if let h = histories[connectionID] { return h }
        let h = QueryHistory(directory: baseDirectory.appendingPathComponent("History", isDirectory: true),
                             connectionID: connectionID)
        histories[connectionID] = h
        return h
    }

    /// The consoles of one connection.
    static func consoles(for connectionID: UUID) -> ScratchpadStore {
        if let d = scratchpadStores[connectionID] { return d }
        let d = ScratchpadStore(
            directory: Self.consolesRoot(base: baseDirectory).appendingPathComponent(connectionID.uuidString, isDirectory: true),
            legacyConsoles: [baseDirectory.appendingPathComponent("Consoles/consoles-\(connectionID.uuidString).json")],
            legacyScratchpads: [
                baseDirectory.appendingPathComponent("Scratchpads/scratchpads-\(connectionID.uuidString).json"),
                baseDirectory.appendingPathComponent("Drafts/drafts-\(connectionID.uuidString).json"),
            ],
            connectionID: connectionID, trash: trashOverride)
        scratchpadStores[connectionID] = d
        return d
    }

    /// The old name, kept for callers outside this folder.
    static func scratchpads(for connectionID: UUID) -> ScratchpadStore { consoles(for: connectionID) }

    /// Forget the instances of a deleted connection, so nothing writes its files again.
    static func forget(connection id: UUID) {
        histories[id] = nil
        scratchpadStores[id] = nil
    }

    /// Forget the instances (the self-test switches folders).
    static func reset() {
        _saved = nil
        histories = [:]
        scratchpadStores = [:]
    }

    static var preferences: AppPreferences? { preferencesOverride ?? AppServices.shared?.preferences }
}

/// Small query-tab settings.
@MainActor
enum QuerySettings {
    /// Ask the server to check statements while typing. On unless turned off.
    static var serverSyntaxCheck: Bool {
        get { QueryStores.preferences?.string("query.serverSyntaxCheck") != "off" }
        set { QueryStores.preferences?.set(newValue ? "on" : "off", for: "query.serverSyntaxCheck") }
    }

    /// Editor height as a share of the tab, 0.15 to 0.85.
    static var editorFraction: CGFloat {
        get {
            let v = QueryStores.preferences?.string("query.editorFraction").flatMap(Double.init) ?? 0.42
            return CGFloat(min(max(v, 0.15), 0.85))
        }
        set { QueryStores.preferences?.set(String(format: "%.3f", Double(newValue)), for: "query.editorFraction") }
    }

    /// Keys of the consoles tree's expanded rows.
    static var expandedKeys: Set<String> {
        get {
            guard let s = QueryStores.preferences?.string("consoles.expanded") else { return ["root", "consoles"] }
            return Set(s.split(separator: "\n").map(String.init))
        }
        set { QueryStores.preferences?.set(newValue.sorted().joined(separator: "\n"), for: "consoles.expanded") }
    }

    /// History and Favourites in the consoles tree: the active connection's only, or every connection's.
    static var treeShowsAllConnections: Bool {
        get { QueryStores.preferences?.string("consoles.scope") == "all" }
        set { QueryStores.preferences?.set(newValue ? "all" : "active", for: "consoles.scope") }
    }

    /// Consoles sorted by name (the default) or newest edit first.
    static var consolesByRecent: Bool {
        get { QueryStores.preferences?.string("consoles.sort") == "recent" }
        set { QueryStores.preferences?.set(newValue ? "recent" : "name", for: "consoles.sort") }
    }

    /// Rows a console reads before it stops and says so. Exports are never limited.
    static var rowLimit: Int {
        get { QueryStores.preferences?.string("query.rowLimit").flatMap(Int.init).map { max(100, $0) } ?? 50_000 }
        set { QueryStores.preferences?.set(String(newValue), for: "query.rowLimit") }
    }

    /// Wrap long lines in the editor.
    static var wrapLines: Bool {
        get { QueryStores.preferences?.string("query.wrap") == "on" }
        set { QueryStores.preferences?.set(newValue ? "on" : "off", for: "query.wrap") }
    }
}

/// The consoles of one connection, kept as `.sql` files in `<store>/consoles/<connection-id>/` (see `ConsoleFolder`).
/// The first read moves the old JSON files over (renaming old scratchpads as DataGrip would) and removes them
/// only after every console was written and read back.
actor ScratchpadStore {
    nonisolated let folderURL: URL
    nonisolated let connectionID: UUID
    private let folder: ConsoleFolder
    private let history: ConsoleHistory

    init(directory: URL, legacyConsoles: [URL], legacyScratchpads: [URL], connectionID: UUID, trash: URL? = nil) {
        folderURL = directory
        self.connectionID = connectionID
        folder = ConsoleFolder(directory: directory, legacyConsoles: legacyConsoles, legacyScratchpads: legacyScratchpads)
        history = ConsoleHistory(folder: folder)
        if let dir = trash {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            folder.trasher = { url in
                var dest = dir.appendingPathComponent(url.lastPathComponent)
                var n = 1
                while FileManager.default.fileExists(atPath: dest.path) {
                    dest = dir.appendingPathComponent("\(n)-\(url.lastPathComponent)")
                    n += 1
                }
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            }
        }
    }

    /// Newest edit first.
    func all() -> [Scratchpad] { folder.all().sorted { $0.updatedAt > $1.updatedAt } }

    /// The ones to reopen as tabs, in tab order.
    func open() -> [Scratchpad] {
        folder.all().filter(\.isOpen).sorted { ($0.order, $0.updatedAt) < ($1.order, $1.updatedAt) }
    }

    func get(_ id: UUID) -> Scratchpad? { folder.get(id) }

    var names: [String] { folder.names }

    var nextOrder: Int { folder.nextOrder }

    /// Why an old file could not be moved over, if it could not.
    var migrationProblem: String? { _ = folder.all(); return folder.migrationProblem }

    func fileURL(of id: UUID) -> URL? { _ = folder.all(); return folder.fileURL(of: id) }

    /// A new console with the lowest free default name (or `name`), stored at once.
    func create(text: String = "", database: String?, isOpen: Bool, takenAlso: [String] = [], name: String? = nil,
                pinned: Bool = false) -> Scratchpad {
        let taken = folder.names + takenAlso
        let title = name.flatMap(ConsoleNaming.withSuffix).map { ConsoleNaming.unique($0, taken: taken) }
            ?? ConsoleNaming.next(taken: taken)
        let p = Scratchpad(title: title, text: text, order: folder.nextOrder, database: database,
                           renamed: name != nil, isOpen: isOpen, pinned: pinned)
        return save(p)
    }

    @discardableResult
    func save(_ pad: Scratchpad) -> Scratchpad {
        (try? folder.save(pad)) ?? pad
    }

    /// Changes only the fields `change` touches, keeping the newest text.
    @discardableResult
    func update(_ id: UUID, _ change: (inout Scratchpad) -> Void) -> Scratchpad? {
        (try? folder.update(id, change)) ?? nil
    }

    /// Moves the console and its history to the Trash.
    @discardableResult
    func remove(id: UUID) -> URL? { (try? folder.remove(id: id)) ?? nil }

    /// Forget a console that moved away; its history folder is returned so the new owner can take it.
    func removeForMove(id: UUID) -> URL? { (try? folder.removeForMove(id: id)) ?? nil }
    func adoptHistory(from dir: URL, id: UUID) { folder.adoptHistory(from: dir, id: id) }

    /// Looks at the folder again (files added, deleted or edited by hand).
    func rescan() -> ConsoleFolder.Scan { _ = folder.all(); return folder.rescan() }

    // MARK: Local history

    func snapshot(_ id: UUID, text: String, reason: ConsoleHistory.Reason, now: Date = Date()) {
        history.snapshot(id, text: text, reason: reason, now: now)
    }
    func snapshots(of id: UUID) -> [ConsoleHistory.Snapshot] { history.list(id) }
    func snapshotText(of id: UUID, _ s: ConsoleHistory.Snapshot) -> String? { history.text(id, s) }
    func labelSnapshot(of id: UUID, _ s: ConsoleHistory.Snapshot, _ label: String?) { history.setLabel(id, s, label) }
    func deleteSnapshot(of id: UUID, _ s: ConsoleHistory.Snapshot) { history.delete(id, s) }
}
