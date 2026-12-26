import Foundation
import DataArmCore

extension Notification.Name {
    /// Posted on the main thread when a `SchemaCache` got new data. `object` is the cache.
    static let dataArmSchemaCacheDidChange = Notification.Name("dataarm.schemaCacheDidChange")
}

/// Names for autocomplete: databases, tables and columns, for one session (one workspace window).
/// Every query tab of the window shares it.
///
/// Reads run off the main thread; lookups answer at once from memory. A lookup for something not loaded
/// yet starts a load and returns what it has (usually nothing); the editor asks again on the next key.
/// One database costs two queries: its tables, and all of its columns in one go.
@MainActor
final class SchemaCache {
    struct DatabaseEntry {
        var tables: [CompletionTable] = []
        /// Lower-cased table name to its summary (row estimate for the risk sheet).
        var summaries: [String: TableSummary] = [:]
        /// Exact table name to its columns, and a lower-cased copy of the keys for loose matches.
        var columns: [String: [CompletionColumn]] = [:]
        var lowerColumns: [String: [CompletionColumn]] = [:]
    }

    private(set) weak var session: Session?
    private(set) var databases: [String] = []
    private var entries: [String: DatabaseEntry] = [:]
    private var loading: Set<String> = []
    private var loadingDatabases = false
    private var generation = 0
    private var refreshTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Databases that failed to load, so a typo in `db.` does not query the server on every key.
    private var failed: [String: Date] = [:]

    /// How many loads ran. The self-test reads it.
    private(set) var loadCount = 0

    // MARK: One per session

    private static var caches: [ObjectIdentifier: SchemaCache] = [:]

    static func shared(for session: Session) -> SchemaCache {
        caches = caches.filter { $0.value.session != nil }
        let key = ObjectIdentifier(session)
        if let c = caches[key], c.session === session { return c }
        let c = SchemaCache(session: session)
        caches[key] = c
        return c
    }

    init(session: Session) {
        self.session = session
        let center = NotificationCenter.default
        // The workspace reloading its schema (⌘R, the toolbar, switching database, after a reconnect)
        // starts with a `.loading` change. That is our cue to read everything again.
        observers.append(center.addObserver(forName: .schemaModelDidChange, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                // A full reload starts with `.loading`; one database loading lazily carries its name and is not a reload.
                guard let self, let model = note.object as? SchemaModel, model.session === self.session,
                      model.state == .loading, note.userInfo?["database"] == nil else { return }
                self.invalidate()
            }
        })
        observers.append(center.addObserver(forName: .dataArmSessionReconnected, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? Session) === self.session else { return }
                self.invalidate()
            }
        })
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: Lookups (synchronous, from memory)

    func isLoaded(_ database: String) -> Bool { entries[database] != nil }

    func tables(in database: String?) -> [CompletionTable] {
        guard let db = database else { return [] }
        if let e = entries[db] { return e.tables }
        load(db)
        return []
    }

    func columns(of table: String, in database: String?) -> [CompletionColumn] {
        guard let db = database else { return [] }
        guard let e = entries[db] else { load(db); return [] }
        return e.columns[table] ?? e.lowerColumns[table.lowercased()] ?? []
    }

    func summary(of table: String, in database: String?) -> TableSummary? {
        guard let db = database else { return nil }
        return entries[db]?.summaries[table.lowercased()]
    }

    /// Database names. Starts the first read when there are none yet.
    var databaseNames: [String] {
        if databases.isEmpty { loadDatabaseList() }
        return databases
    }

    /// Start reading `database` if it is not in memory. Cheap to call often.
    func ensureLoaded(_ database: String?) {
        if databases.isEmpty { loadDatabaseList() }
        if let database, entries[database] == nil { load(database) }
    }

    // MARK: Refresh

    /// The schema changed (DDL, ⌘R, reconnect). Keeps answering from the old data until the new data is in,
    /// so suggestions never blink empty. Calls that come close together share one reload.
    func invalidate() {
        generation += 1
        failed = [:]
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled else { return }
            self.reloadEverything()
        }
    }

    /// Waits until nothing is loading. For the self-test.
    func waitUntilIdle(timeout: Duration = .seconds(10)) async {
        let start = ContinuousClock.now
        try? await Task.sleep(for: .milliseconds(100))
        while (refreshTask != nil || !loading.isEmpty || loadingDatabases), ContinuousClock.now - start < timeout {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func reloadEverything() {
        refreshTask = nil
        loadDatabaseList(force: true)
        loading = []
        for db in entries.keys { load(db, force: true) }
    }

    // MARK: Loading

    private func loadDatabaseList(force: Bool = false) {
        guard let session, !loadingDatabases || force else { return }
        loadingDatabases = true
        let gen = generation
        Task { [weak self] in
            let names = try? await session.schema.databases()
            guard let self else { return }
            self.loadingDatabases = false
            guard let names, gen == self.generation else { return }
            self.databases = names
            self.changed()
        }
    }

    private func load(_ database: String, force: Bool = false) {
        guard let session else { return }
        if loading.contains(database) && !force { return }
        if !force, let when = failed[database], Date().timeIntervalSince(when) < 30 { return }
        loading.insert(database)
        loadCount += 1
        let gen = generation
        Task { [weak self] in
            let result: Result<DatabaseEntry, Error>
            do {
                async let t = session.schema.tables(in: database)
                async let c = session.schema.columnNames(in: database)
                let (tables, columns) = try await (t, c)
                // Building the lookup tables for 40,000 columns is real work; keep it off the main thread.
                result = .success(await Task.detached(priority: .userInitiated) {
                    Self.makeEntry(tables: tables, columns: columns)
                }.value)
            } catch {
                result = .failure(error)
            }
            guard let self, gen == self.generation else { return }
            self.loading.remove(database)
            switch result {
            case .success(let entry):
                self.entries[database] = entry
                self.failed[database] = nil
            case .failure:
                self.failed[database] = Date()
            }
            self.changed()
        }
    }

    nonisolated private static func makeEntry(tables: [TableSummary], columns: [String: [String]]) -> DatabaseEntry {
        var e = DatabaseEntry()
        e.tables.reserveCapacity(tables.count)
        e.summaries.reserveCapacity(tables.count)
        for t in tables {
            e.tables.append(CompletionTable(name: t.name, isView: t.kind == .view))
            e.summaries[t.name.lowercased()] = t
        }
        e.columns.reserveCapacity(columns.count)
        e.lowerColumns.reserveCapacity(columns.count)
        for (table, names) in columns {
            let list = names.map { CompletionColumn(name: $0) }
            e.columns[table] = list
            e.lowerColumns[table.lowercased()] = list
        }
        return e
    }

    private func changed() {
        NotificationCenter.default.post(name: .dataArmSchemaCacheDidChange, object: self)
    }
}

/// What one query tab hands its editor. The tab's current database answers for "no database given".
@MainActor
final class QueryCompletionSource: SQLCompletionSource {
    let cache: SchemaCache
    private let currentDatabase: () -> String?

    init(cache: SchemaCache, currentDatabase: @escaping () -> String?) {
        self.cache = cache
        self.currentDatabase = currentDatabase
    }

    var databases: [String] { cache.databaseNames }

    func tables(in database: String?) -> [CompletionTable] {
        cache.tables(in: database ?? currentDatabase())
    }

    func columns(of table: String, in database: String?) -> [CompletionColumn] {
        cache.columns(of: table, in: database ?? currentDatabase())
    }
}
