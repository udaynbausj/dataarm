import Foundation

/// What the generated script looks like. Plain values so the app can remember them.
public struct DDLOptions: Codable, Equatable, Sendable {
    public enum ForeignKeyHandling: String, Codable, Sendable, CaseIterable {
        /// Tables come in an order where referenced tables are first.
        case orderTables
        /// Tables in name order, foreign key checks off while they load.
        case disableChecks
    }

    /// `CREATE DATABASE IF NOT EXISTS` and `USE`. The app turns this on for database scope.
    public var includeDatabase = false
    public var qualifyNames = false
    public var ifNotExists = true
    public var dropIfExists = false
    public var stripAutoIncrementCounter = true
    public var stripDefiner = true
    public var includeViews = true
    public var includeRoutines = true
    public var includeTriggers = true
    public var includeEvents = true
    public var foreignKeyHandling: ForeignKeyHandling = .orderTables

    public init() {}
}

/// One object to read the DDL of.
public struct DDLObject: Hashable, Sendable {
    public enum Kind: String, Sendable { case table, view, procedure, function, trigger, event }
    public var database: String
    public var name: String
    public var kind: Kind
    public init(database: String, name: String, kind: Kind) {
        self.database = database
        self.name = name
        self.kind = kind
    }
    public init(_ t: TableSummary) { self.init(database: t.database, name: t.name, kind: t.kind == .view ? .view : .table) }
    public init(_ r: RoutineSummary) { self.init(database: r.database, name: r.name, kind: r.kind == .function ? .function : .procedure) }
}

public enum DDLScope: Sendable {
    case table(database: String, name: String)
    case view(database: String, name: String)
    case routine(database: String, name: String, kind: RoutineKind)
    case tables([DDLObject])
    case database(String)
    case databases([String])

    /// True when the scope is whole databases.
    public var isDatabaseLevel: Bool {
        switch self {
        case .database, .databases: return true
        default: return false
        }
    }
}

/// Builds DDL scripts from what the server says (`SHOW CREATE …`). It reads on the session's control connection,
/// one statement after another, off the main thread. Cancel by cancelling the task.
public enum DDLGenerator {
    public typealias Progress = @Sendable (_ done: Int, _ total: Int) -> Void

    /// Exactly what the server returns, each statement ended with `;`. Nothing else is changed.
    public static func originalDDL(for scope: DDLScope, reader: SchemaReader, progress: Progress? = nil) async throws -> String {
        let data = try await load(scope, options: nil, reader: reader, progress: progress)
        var blocks: [String] = []
        for db in data {
            if let d = db.databaseDDL { blocks.append(d + ";") }
            for item in db.tables + db.views + db.routines + db.triggers + db.events { blocks.append(item.ddl + ";") }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// A clean script that runs elsewhere. Same input and options always give the same text.
    public static func script(for scope: DDLScope, options: DDLOptions, reader: SchemaReader, progress: Progress? = nil) async throws -> String {
        let data = try await load(scope, options: options, reader: reader, progress: progress)
        let version = await reader.session.serverVersion
        return compose(data, options: options, version: version)
    }

    // MARK: Reading

    struct Item { var name: String; var kind: DDLObject.Kind; var ddl = "" }
    struct DatabaseData {
        var name: String
        var databaseDDL: String?
        var tables: [Item] = []
        var views: [Item] = []
        var routines: [Item] = []
        var triggers: [Item] = []
        var events: [Item] = []
        /// Tables left over when foreign keys loop; empty when the order is clean.
        var cycle: [String] = []
    }

    private static func load(_ scope: DDLScope, options: DDLOptions?, reader: SchemaReader, progress: Progress?) async throws -> [DatabaseData] {
        let all = DDLOptions()
        let o = options ?? all
        let ordering = options != nil
        var dbs: [DatabaseData] = []

        switch scope {
        case .table(let d, let n): dbs = [select(d, [DDLObject(database: d, name: n, kind: .table)])]
        case .view(let d, let n): dbs = [select(d, [DDLObject(database: d, name: n, kind: .view)])]
        case .routine(let d, let n, let k):
            dbs = [select(d, [DDLObject(database: d, name: n, kind: k == .function ? .function : .procedure)])]
        case .tables(let objects):
            var order: [String] = []
            for obj in objects where !order.contains(obj.database) { order.append(obj.database) }
            dbs = order.map { d in select(d, objects.filter { $0.database == d }) }
        case .database(let d): dbs = [try await whole(d, o, reader)]
        case .databases(let list): for d in list { dbs.append(try await whole(d, o, reader)) }
        }
        if scope.isDatabaseLevel { for i in dbs.indices { dbs[i].databaseDDL = "" } }

        // Dependency order. Original DDL keeps name order: it is what the server lists.
        if ordering {
            for i in dbs.indices where dbs[i].tables.count > 1 && o.foreignKeyHandling == .orderTables {
                let deps = try await foreignKeyDependencies(dbs[i].name, reader)
                let r = sorted(dbs[i].tables.map(\.name), deps: deps)
                let byName = Dictionary(uniqueKeysWithValues: dbs[i].tables.map { ($0.name, $0) })
                dbs[i].tables = r.order.compactMap { byName[$0] }
                dbs[i].cycle = r.cycle
            }
            for i in dbs.indices where dbs[i].views.count > 1 {
                let deps = (try? await viewDependencies(dbs[i].name, reader)) ?? [:]
                let byName = Dictionary(uniqueKeysWithValues: dbs[i].views.map { ($0.name, $0) })
                dbs[i].views = sorted(dbs[i].views.map(\.name), deps: deps).order.compactMap { byName[$0] }
            }
        }

        let total = dbs.reduce(0) { $0 + ($1.databaseDDL == nil ? 0 : 1) + $1.tables.count + $1.views.count + $1.routines.count + $1.triggers.count + $1.events.count }
        var done = 0
        progress?(0, total)
        func step() { done += 1; progress?(done, total) }

        for i in dbs.indices {
            let d = dbs[i].name
            if dbs[i].databaseDDL != nil {
                dbs[i].databaseDDL = try await showCreate("DATABASE", SQLQuote.identifier(d), column: 1, reader)
                step()
            }
            for kp in [\DatabaseData.tables, \.views, \.routines, \.triggers, \.events] as [WritableKeyPath<DatabaseData, [Item]>] {
                for j in dbs[i][keyPath: kp].indices {
                    try Task.checkCancellation()
                    let item = dbs[i][keyPath: kp][j]
                    let q = SQLQuote.qualified(database: d, table: item.name)
                    let ddl: String
                    switch item.kind {
                    case .table: ddl = try await showCreate("TABLE", q, column: 1, reader)
                    case .view: ddl = try await showCreate("VIEW", q, column: 1, reader)
                    case .procedure: ddl = try await showCreate("PROCEDURE", q, column: 2, reader)
                    case .function: ddl = try await showCreate("FUNCTION", q, column: 2, reader)
                    case .trigger: ddl = try await showCreate("TRIGGER", q, column: 2, reader)
                    case .event: ddl = try await showCreate("EVENT", q, column: 3, reader)
                    }
                    dbs[i][keyPath: kp][j].ddl = ddl
                    step()
                }
            }
        }
        return dbs
    }

    private static func select(_ db: String, _ objects: [DDLObject]) -> DatabaseData {
        var d = DatabaseData(name: db)
        for o in objects {
            let item = Item(name: o.name, kind: o.kind)
            switch o.kind {
            case .table: d.tables.append(item)
            case .view: d.views.append(item)
            case .procedure, .function: d.routines.append(item)
            case .trigger: d.triggers.append(item)
            case .event: d.events.append(item)
            }
        }
        return d
    }

    private static func whole(_ db: String, _ o: DDLOptions, _ reader: SchemaReader) async throws -> DatabaseData {
        var d = DatabaseData(name: db)
        for t in try await reader.tables(in: db) {
            if t.kind == .view { if o.includeViews { d.views.append(Item(name: t.name, kind: .view)) } }
            else { d.tables.append(Item(name: t.name, kind: .table)) }
        }
        if o.includeRoutines {
            for r in try await reader.routines(in: db) {
                d.routines.append(Item(name: r.name, kind: r.kind == .function ? .function : .procedure))
            }
        }
        if o.includeTriggers {
            for n in try await names("SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = \(SQLQuote.string(db)) ORDER BY TRIGGER_NAME", reader) {
                d.triggers.append(Item(name: n, kind: .trigger))
            }
        }
        if o.includeEvents {
            for n in try await names("SELECT EVENT_NAME FROM information_schema.EVENTS WHERE EVENT_SCHEMA = \(SQLQuote.string(db)) ORDER BY EVENT_NAME", reader) {
                d.events.append(Item(name: n, kind: .event))
            }
        }
        return d
    }

    private static func text(_ row: [CellValue], _ i: Int) -> String? {
        guard i < row.count else { return nil }
        switch row[i] {
        case .null: return nil
        case .text(let s): return s
        case .bytes(let d): return String(decoding: d, as: UTF8.self)
        }
    }

    private static func names(_ sql: String, _ reader: SchemaReader) async throws -> [String] {
        try await reader.session.runOnControl(sql).rows.compactMap { text($0, 0) }
    }

    private static func showCreate(_ what: String, _ name: String, column: Int, _ reader: SchemaReader) async throws -> String {
        let rows = try await reader.session.runOnControl("SHOW CREATE \(what) \(name)").rows
        guard let ddl = rows.first.flatMap({ text($0, column) }), !ddl.isEmpty else {
            throw DataArmError.invalid("The server did not show the definition of \(what.lowercased()) \(name). You may lack the privilege.")
        }
        return ddl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// child table -> tables it references, inside the same database.
    private static func foreignKeyDependencies(_ db: String, _ reader: SchemaReader) async throws -> [String: Set<String>] {
        let s = SQLQuote.string(db)
        let rows = try await reader.session.runOnControl("""
            SELECT DISTINCT TABLE_NAME, REFERENCED_TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = \(s) AND REFERENCED_TABLE_SCHEMA = \(s) AND REFERENCED_TABLE_NAME IS NOT NULL
            """).rows
        var out: [String: Set<String>] = [:]
        for r in rows { if let a = text(r, 0), let b = text(r, 1), a != b { out[a, default: []].insert(b) } }
        return out
    }

    /// view -> views it selects from (MySQL 8.0.13 and later).
    private static func viewDependencies(_ db: String, _ reader: SchemaReader) async throws -> [String: Set<String>] {
        let s = SQLQuote.string(db)
        let rows = try await reader.session.runOnControl("""
            SELECT DISTINCT VIEW_NAME, TABLE_NAME FROM information_schema.VIEW_TABLE_USAGE
            WHERE VIEW_SCHEMA = \(s) AND TABLE_SCHEMA = \(s)
            """).rows
        var out: [String: Set<String>] = [:]
        for r in rows { if let a = text(r, 0), let b = text(r, 1), a != b { out[a, default: []].insert(b) } }
        return out
    }

    /// Stable order: names stay alphabetical unless a dependency forces one later. `cycle` is what could not be placed.
    static func sorted(_ names: [String], deps: [String: Set<String>]) -> (order: [String], cycle: [String]) {
        let present = Set(names)
        var placed = Set<String>()
        var order: [String] = []
        var remaining = names.sorted()
        while !remaining.isEmpty {
            var next: [String] = []
            for n in remaining {
                if (deps[n] ?? []).allSatisfy({ placed.contains($0) || !present.contains($0) }) {
                    placed.insert(n); order.append(n)
                } else { next.append(n) }
            }
            if next.count == remaining.count { return (order + next, next) }
            remaining = next
        }
        return (order, [])
    }

    // MARK: Writing

    private static func compose(_ data: [DatabaseData], options o: DDLOptions, version: String) -> String {
        var header = ["-- Source: " + data.map { SQLQuote.identifier($0.name) }.joined(separator: ", ") + (version.isEmpty ? "" : " on MySQL \(version)")]
        let count = { (kp: KeyPath<DatabaseData, [Item]>) in data.reduce(0) { $0 + $1[keyPath: kp].count } }
        func plural(_ n: Int, _ w: String) -> String { "\(n) \(w)\(n == 1 ? "" : "s")" }
        var counts = [plural(count(\.tables), "table"), plural(count(\.views), "view"), plural(count(\.routines), "routine")]
        if count(\.triggers) > 0 { counts.append(plural(count(\.triggers), "trigger")) }
        if count(\.events) > 0 { counts.append(plural(count(\.events), "event")) }
        header.append("-- " + counts.joined(separator: ", "))

        var blocks = [header.joined(separator: "\n")]
        for db in data {
            let useDatabase = o.includeDatabase || data.count > 1
            if useDatabase, let create = db.databaseDDL {
                blocks.append(create.replacingOccurrences(of: "CREATE DATABASE ", with: "CREATE DATABASE IF NOT EXISTS ", options: [], range: create.range(of: "CREATE DATABASE ")) + ";")
            } else if useDatabase {
                blocks.append("CREATE DATABASE IF NOT EXISTS \(SQLQuote.identifier(db.name));")
            }
            if useDatabase { blocks.append("USE \(SQLQuote.identifier(db.name));") }

            func q(_ n: String) -> String { SQLQuote.qualified(database: o.qualifyNames ? db.name : "", table: n) }
            let wrap = !db.tables.isEmpty && (!db.cycle.isEmpty || (o.foreignKeyHandling == .disableChecks && db.tables.count > 1))
            if wrap {
                blocks.append(db.cycle.isEmpty ? "-- Foreign key checks are off while the tables load."
                              : "-- Foreign keys loop between: \(db.cycle.joined(separator: ", ")). Checks are off while the tables load.")
                blocks.append("SET FOREIGN_KEY_CHECKS = 0;")
            }
            if o.dropIfExists {
                for v in db.views.reversed() { blocks.append("DROP VIEW IF EXISTS \(q(v.name));") }
                for t in db.tables.reversed() { blocks.append("DROP TABLE IF EXISTS \(q(t.name));") }
            }
            for t in db.tables { blocks.append(rewrite(t, db.name, o) + ";") }
            for v in db.views { blocks.append(rewrite(v, db.name, o) + ";") }
            if wrap { blocks.append("SET FOREIGN_KEY_CHECKS = 1;") }
            for item in db.routines + db.triggers + db.events {
                if o.dropIfExists { blocks.append("DROP \(item.kind.rawValue.uppercased()) IF EXISTS \(q(item.name));") }
                let body = rewrite(item, db.name, o)
                let mark = ["//", "$$", "%%", "##", "@@"].first { !body.contains($0) } ?? "//"
                blocks.append("DELIMITER \(mark)\n\(body)\n\(mark)\nDELIMITER ;")
            }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    static func rewrite(_ item: Item, _ db: String, _ o: DDLOptions) -> String {
        var s = item.ddl
        if o.stripDefiner && item.kind != .table { s = removeDefiner(s) }
        if item.kind == .table && o.stripAutoIncrementCounter { s = removeAutoIncrement(s) }
        let own = SQLQuote.identifier(db) + "."
        if item.kind == .view && !o.qualifyNames { s = s.replacingOccurrences(of: own, with: "") }
        // The name after the keyword: qualify it (or not) and add IF NOT EXISTS on tables.
        let word = item.kind.rawValue.uppercased()
        let plain = SQLQuote.identifier(item.name)
        let qualified = own + plain
        for candidate in [word + " " + qualified, word + " " + plain] {
            guard let r = s.range(of: candidate) else { continue }
            let name = o.qualifyNames ? qualified : plain
            let ine = item.kind == .table && o.ifNotExists ? "IF NOT EXISTS " : ""
            s.replaceSubrange(r, with: word + " " + ine + name)
            break
        }
        return s
    }

    private static let definerPattern = try! NSRegularExpression(
        pattern: "DEFINER\\s*=\\s*(?:`(?:[^`]|``)*`|[^\\s@]+)@(?:`(?:[^`]|``)*`|[^\\s]+)\\s*")

    static func removeDefiner(_ s: String) -> String {
        let ns = s as NSString
        guard let m = definerPattern.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return s }
        return ns.replacingCharacters(in: m.range, with: "")
    }

    /// Only the table options at the end hold the counter; a column default could say the same words.
    static func removeAutoIncrement(_ s: String) -> String {
        guard let nl = s.lastIndex(of: "\n") else { return s }
        let last = String(s[nl...])
        return String(s[..<nl]) + last.replacingOccurrences(of: " AUTO_INCREMENT=[0-9]+", with: "", options: .regularExpression)
    }
}
