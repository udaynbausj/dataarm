import Foundation
import DataArmCore

extension Notification.Name {
    /// Posted on the main thread when the model changed. With `userInfo["database"]` only that one database's
    /// contents changed (a lazy load or its refresh); without it the whole model did (database list, reload,
    /// current database). `userInfo["currentOnly"]` means only `currentDatabase` moved.
    static let schemaModelDidChange = Notification.Name("dataarm.schemaModelDidChange")
    /// Posted on the main thread when a refresh starts or ends (`SchemaModel.isRefreshing` flipped).
    static let schemaModelRefreshingDidChange = Notification.Name("dataarm.schemaModelRefreshingDidChange")
}

/// What the sidebar, the toolbar and the palette show: every database, and the tables and routines of the
/// ones the user opened. Reads run off the main thread (the session is an actor); results come back here.
///
/// A database's contents are read only when something asks for them (the tree expanding it, the palette, the
/// current database), so a server with 60 databases of 2,000 tables opens as fast as one with one.
@MainActor
final class SchemaModel {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    /// Tables and routines of one database.
    struct Contents {
        var tables: [TableSummary] = []
        var routines: [RoutineSummary] = []
        var state: LoadState = .idle
    }

    static let systemDatabases: Set<String> = ["information_schema", "mysql", "performance_schema", "sys"]

    let session: Session
    private(set) var databases: [String] = []
    /// The database new scratchpads start in. The toolbar shows it; the tree's selection moves it.
    private(set) var currentDatabase: String?
    /// State of the database list and of the last full reload.
    private(set) var state: LoadState = .idle
    private(set) var databasesFailed: String?
    private(set) var contents: [String: Contents] = [:]

    /// Refreshes running now (⌘R, the toolbar button, the tree's Refresh). They can overlap, so this is a count.
    private(set) var refreshCount = 0
    var isRefreshing: Bool { refreshCount > 0 }

    private func beginRefresh() {
        refreshCount += 1
        if refreshCount == 1 { NotificationCenter.default.post(name: .schemaModelRefreshingDidChange, object: self) }
    }
    private func endRefresh() {
        refreshCount -= 1
        if refreshCount == 0 { NotificationCenter.default.post(name: .schemaModelRefreshingDidChange, object: self) }
    }

    private var generation = 0
    private var loads: [String: Task<Void, Never>] = [:]

    init(session: Session, initialDatabase: String?) {
        self.session = session
        self.currentDatabase = initialDatabase
    }

    // MARK: Reading

    /// Tables of the current database (empty until loaded).
    var tables: [TableSummary] { currentDatabase.flatMap { contents[$0]?.tables } ?? [] }
    var routines: [RoutineSummary] { currentDatabase.flatMap { contents[$0]?.routines } ?? [] }

    var userDatabases: [String] { databases.filter { !Self.systemDatabases.contains($0) } }
    var systemDatabaseNames: [String] { databases.filter { Self.systemDatabases.contains($0) } }

    func contents(of database: String) -> Contents? { contents[database] }

    /// Every table of every database that is loaded.
    var loadedTables: [TableSummary] {
        var out: [TableSummary] = []
        for db in databases { if let c = contents[db] { out.append(contentsOf: c.tables) } }
        return out
    }

    // MARK: Loading

    /// First load: the database list, then the current database's contents.
    func start() async {
        generation += 1
        let gen = generation
        state = .loading
        changed()
        do {
            let dbs = try await session.schema.databases()
            guard gen == generation else { return }
            databases = dbs
            databasesFailed = nil
            if let current = currentDatabase, dbs.contains(current) {
                // keep it
            } else {
                let user = dbs.filter { !Self.systemDatabases.contains($0) }
                currentDatabase = user.count == 1 ? user[0] : nil
            }
        } catch {
            guard gen == generation else { return }
            databasesFailed = error.dataArmMessage
            state = .failed(error.dataArmMessage)
            changed()
            return
        }
        if let db = currentDatabase { await loadNow(db) }
        guard gen == generation else { return }
        state = .loaded
        changed()
    }

    /// Makes `name` the database for new scratchpads and reads it if needed. Cheap: nothing else is reloaded.
    func selectDatabase(_ name: String) async {
        guard name != currentDatabase else { return }
        currentDatabase = name
        NotificationCenter.default.post(name: .schemaModelDidChange, object: self, userInfo: ["currentOnly": true])
        if contents[name]?.state != .loaded { await loadNow(name) }
    }

    /// Reads `database` in the background unless it is loaded or loading. The change arrives as a notification.
    func load(_ database: String) {
        if let c = contents[database], c.state == .loaded || c.state == .loading { return }
        Task { await loadNow(database) }
    }

    /// Reads every user database that is not loaded yet, a few at a time. For the palette.
    func loadAllInBackground() {
        let missing = userDatabases.filter { contents[$0]?.state != .loaded && contents[$0]?.state != .loading }
        guard !missing.isEmpty else { return }
        Task {
            var i = 0
            while i < missing.count {
                let batch = missing[i..<min(i + 4, missing.count)]
                await withTaskGroup(of: Void.self) { group in
                    for db in batch { group.addTask { await self.loadNow(db) } }
                }
                i += 4
            }
        }
    }

    /// Reads `database` and waits for it. A load already running is shared.
    func loadNow(_ database: String) async {
        if let running = loads[database] { await running.value; return }
        let gen = generation
        var c = contents[database] ?? Contents()
        c.state = .loading
        contents[database] = c
        changed(database)
        let session = self.session
        let task = Task { @MainActor in
            do {
                async let t = session.schema.tables(in: database)
                async let r = session.schema.routines(in: database)
                let (tables, routines) = try await (t, r)
                guard gen == self.generation else { return }
                self.contents[database] = Contents(tables: tables, routines: routines, state: .loaded)
            } catch {
                guard gen == self.generation else { return }
                var failed = self.contents[database] ?? Contents()
                failed.state = .failed(error.dataArmMessage)
                self.contents[database] = failed
            }
            self.changed(database)
        }
        loads[database] = task
        await task.value
        loads[database] = nil
    }

    /// Reads the database list and every loaded database again (⌘R). What was on screen stays until the new
    /// data is in, so nothing blinks.
    func reload() async {
        beginRefresh()
        defer { endRefresh() }
        generation += 1
        let gen = generation
        loads = [:]
        if databases.isEmpty {
            await start()
            return
        }
        state = .loading
        changed()
        if let dbs = try? await session.schema.databases(), gen == generation {
            databases = dbs
            contents = contents.filter { dbs.contains($0.key) }
            structures = [:]
            structureErrors = [:]
        }
        let loaded = Array(contents.keys)
        await withTaskGroup(of: Void.self) { group in
            for db in loaded { group.addTask { await self.loadNow(db) } }
        }
        guard gen == generation else { return }
        if let db = currentDatabase, contents[db] == nil { await loadNow(db) }
        state = .loaded
        changed()
    }

    /// Reads one database again (its context menu).
    func refresh(_ database: String) async {
        beginRefresh()
        defer { endRefresh() }
        loads[database] = nil
        await loadNow(database)
    }

    /// Tables of another database, for `db.table` in the palette. Reads it if needed.
    func tables(inOther database: String) async -> [TableSummary] {
        if contents[database]?.state != .loaded { await loadNow(database) }
        return contents[database]?.tables ?? []
    }

    // MARK: Table structure (the tree's columns, indexes and foreign keys)

    /// Columns, indexes and foreign keys of tables the tree expanded, by `TableSummary.id`.
    private(set) var structures: [String: TableStructure] = [:]
    private(set) var structureErrors: [String: String] = [:]
    private var structureLoads: Set<String> = []

    func structure(of table: TableSummary) -> TableStructure? { structures[table.id] }

    /// Reads one table's structure in the background unless it is read or being read. The change arrives as a
    /// notification with `database` and `table` in its user info.
    func loadStructure(_ table: TableSummary) {
        let key = table.id
        guard structures[key] == nil, !structureLoads.contains(key) else { return }
        structureLoads.insert(key)
        structureErrors[key] = nil
        let session = self.session
        let gen = generation
        Task { @MainActor in
            do {
                let s = try await session.schema.structure(database: table.database, table: table.name)
                if gen == self.generation { self.structures[key] = s }
            } catch {
                if gen == self.generation { self.structureErrors[key] = error.dataArmMessage }
            }
            self.structureLoads.remove(key)
            NotificationCenter.default.post(name: .schemaModelDidChange, object: self,
                                            userInfo: ["database": table.database, "table": key])
        }
    }

    func isLoadingStructure(_ table: TableSummary) -> Bool { structureLoads.contains(table.id) }

    private func changed(_ database: String? = nil) {
        NotificationCenter.default.post(name: .schemaModelDidChange, object: self,
                                        userInfo: database.map { ["database": $0] })
    }
}
