import Foundation
import Testing
@testable import DataArmCore

struct DDLGeneratorTextTests {
    @Test func definerIsRemovedFromEveryKind() {
        #expect(DDLGenerator.removeDefiner("CREATE DEFINER=`root`@`%` PROCEDURE `p`() BEGIN END") == "CREATE PROCEDURE `p`() BEGIN END")
        #expect(DDLGenerator.removeDefiner("CREATE ALGORITHM=UNDEFINED DEFINER=`a b`@`10.%` SQL SECURITY DEFINER VIEW `v` AS select 1")
                == "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1")
        #expect(DDLGenerator.removeDefiner("CREATE DEFINER=root@localhost EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1")
                == "CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1")
    }

    @Test func onlyTheTableCounterIsRemoved() {
        let s = "CREATE TABLE `t` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB AUTO_INCREMENT=12345 DEFAULT CHARSET=utf8mb4"
        let out = DDLGenerator.removeAutoIncrement(s)
        #expect(!out.contains("=12345"))
        #expect(out.contains("`id` int NOT NULL AUTO_INCREMENT,"))
    }

    @Test func orderPutsReferencedFirstAndReportsLoops() {
        let r = DDLGenerator.sorted(["a", "b", "c"], deps: ["a": ["b"], "b": ["c"]])
        #expect(r.order == ["c", "b", "a"] && r.cycle.isEmpty)
        let loop = DDLGenerator.sorted(["a", "b", "c"], deps: ["a": ["b"], "b": ["a"]])
        #expect(loop.order == ["c", "a", "b"] && loop.cycle == ["a", "b"])
    }
}

@Suite(.enabled(if: TestDB.available))
struct DDLGeneratorTests {
    private func withSession<T>(_ body: @Sendable (Session, SchemaReader) async throws -> T) async throws -> T {
        let s = try await TestDB.session()
        do { let r = try await body(s, s.schema); await s.close(); return r } catch { await s.close(); throw error }
    }


    /// A private copy of the dataarm_shop structure. Other tests add and drop tables in dataarm_shop while this one
    /// runs, so anything that compares two reads needs a database nobody else touches.
    private func cloneShop(_ s: Session, _ r: SchemaReader) async throws -> String {
        let db = scratchName()
        try await scratch(s, db)
        var script = ""
        for attempt in 0..<3 {
            do { script = try await DDLGenerator.script(for: .database("dataarm_shop"), options: DDLOptions(), reader: r); break }
            catch { if attempt == 2 { throw error } }
        }
        let qc = try await s.makeQueryConnection(database: db)
        defer { Task { await qc.close() } }
        for st in StatementSplitter.split(script).map(\.text) where !st.contains("`scratch") {
            let x = st.trimmingCharacters(in: .whitespacesAndNewlines)
            if x.isEmpty || x.uppercased().hasPrefix("DELIMITER") || x.hasPrefix("--") && !x.contains("\n") { continue }
            _ = try await qc.run(x, askedBy: .person)
        }
        _ = try await qc.run("ALTER TABLE orders AUTO_INCREMENT = 777777", askedBy: .person)
        return db
    }

    private func scratchName() -> String { "zddl_" + UUID().uuidString.prefix(8).lowercased() }

    /// Runs a script on a fresh connection in `database`, statement by statement; `DELIMITER` lines are client commands.
    private func run(_ script: String, in database: String, _ session: Session) async throws -> Int {
        let qc = try await session.makeQueryConnection(database: database)
        defer { Task { await qc.close() } }
        var n = 0
        for st in StatementSplitter.split(script) {
            let t = st.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.uppercased().hasPrefix("DELIMITER") { continue }
            _ = try await qc.run(t, askedBy: .person)
            n += 1
        }
        return n
    }

    private func scratch(_ session: Session, _ name: String) async throws {
        _ = try await session.runTestWrite("CREATE DATABASE \(SQLQuote.identifier(name))")
    }
    /// Drops a scratch database. This is called from a deferred task, which can run after the
    /// test's own session has closed, so it opens a session of its own. Using the caller's
    /// session left eight scratch databases behind on every test run.
    private func drop(_ session: Session, _ name: String) async {
        guard let own = try? await TestDB.session() else { return }
        _ = try? await own.runTestWrite("DROP DATABASE IF EXISTS \(SQLQuote.identifier(name))")
        await own.close()
    }

    /// A design with the parts that depend on identity removed, so two tables can be compared.
    private func shape(_ d: TableDesign) -> TableDesign {
        var d = d
        d.database = ""; d.name = ""; d.originalName = nil; d.autoIncrement = nil
        let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        for i in d.columns.indices { d.columns[i].id = zero; d.columns[i].originalName = nil }
        for i in d.indexes.indices { d.indexes[i].id = zero; d.indexes[i].originalName = nil }
        for i in d.foreignKeys.indices { d.foreignKeys[i].id = zero; d.foreignKeys[i].originalName = nil; d.foreignKeys[i].referencedDatabase = "" }
        for i in d.checks.indices { d.checks[i].id = zero; d.checks[i].originalName = nil }
        return d
    }

    @Test func tableScriptLoadsBackWithTheSameDesign() async throws {
        try await withSession { s, r in
            let db = scratchName()
            try await scratch(s, db)
            defer { Task { await drop(s, db) } }
            for table in ["all_types", "order_tags", "audit_log", "customers"] {
                let script = try await DDLGenerator.script(for: .table(database: "dataarm_shop", name: table), options: DDLOptions(), reader: r)
                #expect(script.contains("CREATE TABLE IF NOT EXISTS `\(table)`"))
                #expect(!script.contains("USE ") && !script.contains("AUTO_INCREMENT="))
                if table == "customers" { continue } // its foreign keys, if any, need other tables
                _ = try await run(script, in: db, s)
                let a = try await r.design(database: "dataarm_shop", table: table)
                let b = try await r.design(database: db, table: table)
                #expect(shape(a) == shape(b), "design of \(table)")
            }
        }
    }

    @Test func wholeDatabaseRunsIntoAnEmptyDatabase() async throws {
        try await withSession { s, r in
            let db = scratchName()
            try await scratch(s, db)
            defer { Task { await drop(s, db) } }
            var opts = DDLOptions()
            opts.includeDatabase = false
            // Other tests keep short-lived `scratch*` tables in dataarm_shop; they can vanish mid-read.
            var script = ""
            for attempt in 0..<3 {
                do { script = try await DDLGenerator.script(for: .database("dataarm_shop"), options: opts, reader: r); break }
                catch { if attempt == 2 { throw error } }
            }
            #expect(script.contains("-- Source: `dataarm_shop`"))
            // Drop the other tests' scratch tables from the script before loading it.
            let statements = StatementSplitter.split(script).map(\.text).filter { st in !st.contains("`scratch") }
            let qc = try await s.makeQueryConnection(database: db)
            defer { Task { await qc.close() } }
            for t in statements {
                let x = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if x.isEmpty || x.uppercased().hasPrefix("DELIMITER") || x.hasPrefix("--") && !x.contains("\n") { continue }
                _ = try await qc.run(x, askedBy: .person)
            }
            func list(_ d: String) async throws -> [String] {
                try await r.tables(in: d).map { "\($0.kind)-\($0.name)" }.filter { !$0.contains("scratch") }
            }
            // Other tests add and drop tables in dataarm_shop at the same time, so check the seeded ones.
            let loaded = try await list(db)
            for name in ["table-all_types", "table-audit_log", "table-customers", "table-order_tags", "table-orders", "table-products",
                         "view-paid_orders"] { #expect(loaded.contains(name), "\(name)") }
            let routines = try await r.routines(in: db).map(\.name)
            #expect(routines.contains("customer_order_count") && routines.contains("price_with_tax"))
            let view = try await r.structure(database: db, table: "paid_orders").createStatement
            #expect(!view.contains("dataarm_shop"))
        }
    }

    @Test func referencedTablesComeFirst() async throws {
        try await withSession { s, r in
            let db = try await cloneShop(s, r)
            defer { Task { await drop(s, db) } }
            let script = try await DDLGenerator.script(for: .database(db), options: DDLOptions(), reader: r)
            func at(_ t: String) -> Int { script.range(of: "CREATE TABLE IF NOT EXISTS `\(t)`")!.lowerBound.utf16Offset(in: script) }
            #expect(at("customers") < at("orders") && at("products") < at("orders"))
            #expect(script.range(of: "CREATE TABLE IF NOT EXISTS `orders`")!.lowerBound < script.range(of: "VIEW `paid_orders`")!.lowerBound)
            #expect(!script.contains("DEFINER=") && !script.contains("FOREIGN_KEY_CHECKS"))
        }
    }

    @Test func aForeignKeyLoopGetsTheCheckWrapper() async throws {
        try await withSession { s, r in
            let db = scratchName()
            try await scratch(s, db)
            defer { Task { await drop(s, db) } }
            _ = try await run("""
                SET FOREIGN_KEY_CHECKS = 0;
                CREATE TABLE a (id INT PRIMARY KEY, b_id INT, CONSTRAINT fa FOREIGN KEY (b_id) REFERENCES b (id));
                CREATE TABLE b (id INT PRIMARY KEY, a_id INT, CONSTRAINT fb FOREIGN KEY (a_id) REFERENCES a (id));
                """, in: db, s)
            let script = try await DDLGenerator.script(for: .database(db), options: DDLOptions(), reader: r)
            #expect(script.contains("SET FOREIGN_KEY_CHECKS = 0;") && script.contains("SET FOREIGN_KEY_CHECKS = 1;"))
            #expect(script.contains("-- Foreign keys loop between: a, b"))
            // It must load into another empty database.
            let other = scratchName()
            try await scratch(s, other)
            defer { Task { await drop(s, other) } }
            _ = try await run(script, in: other, s)
            #expect(try await r.tables(in: other).map(\.name) == ["a", "b"])
            // The other mode wraps without the loop sentence.
            var o = DDLOptions(); o.foreignKeyHandling = .disableChecks
            let plain = try await DDLGenerator.script(for: .database(db), options: o, reader: r)
            #expect(plain.contains("FOREIGN_KEY_CHECKS = 0") && !plain.contains("loop"))
        }
    }

    @Test func definerAndCounterStayWhenAsked() async throws {
        try await withSession { s, r in
            let db = try await cloneShop(s, r)
            defer { Task { await drop(s, db) } }
            var keep = DDLOptions()
            keep.stripDefiner = false; keep.stripAutoIncrementCounter = false; keep.qualifyNames = true; keep.dropIfExists = true
            let script = try await DDLGenerator.script(for: .database(db), options: keep, reader: r)
            #expect(script.contains("DEFINER="))
            #expect(script.contains("AUTO_INCREMENT="))
            #expect(script.contains("DROP TABLE IF EXISTS `\(db)`.`orders`;"))
            #expect(script.contains("CREATE TABLE IF NOT EXISTS `\(db)`.`orders`"))
            #expect(script.contains("DROP PROCEDURE IF EXISTS `\(db)`.`customer_order_count`;"))
        }
    }

    @Test func twoRunsAreIdenticalAndSplitIntoTheRightStatements() async throws {
        try await withSession { s, r in
            let db = try await cloneShop(s, r)
            defer { Task { await drop(s, db) } }
            let a = try await DDLGenerator.script(for: .database(db), options: DDLOptions(), reader: r)
            let b = try await DDLGenerator.script(for: .database(db), options: DDLOptions(), reader: r)
            #expect(a == b)
            let routines = try await r.routines(in: db).count
            let tables = a.components(separatedBy: "\nCREATE TABLE ").count - 1 + (a.hasPrefix("CREATE TABLE ") ? 1 : 0)
            let statements = StatementSplitter.split(a).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("--") && !$0.uppercased().hasPrefix("DELIMITER") }
            let creates = statements.filter { $0.hasPrefix("CREATE ") }
            #expect(creates.count == tables + 1 + routines)   // + the view
            #expect(creates.filter { $0.contains("PROCEDURE") || $0.contains("FUNCTION") }.allSatisfy { $0.contains("BEGIN") && $0.hasSuffix("END") || !$0.contains("BEGIN") })
        }
    }

    @Test func originalIsWhatTheServerSays() async throws {
        try await withSession { s, r in
            let text = try await DDLGenerator.originalDDL(for: .tables([DDLObject(database: "dataarm_shop", name: "customers", kind: .table),
                                                                       DDLObject(database: "dataarm_shop", name: "paid_orders", kind: .view)]), reader: r)
            let server = try await s.runOnControl("SHOW CREATE TABLE `dataarm_shop`.`customers`").rows[0]
            guard case .text(let create) = server[1] else { Issue.record("no text"); return }
            #expect(text.hasPrefix(create + ";"))
            #expect(text.contains("DEFINER="))
        }
    }

    @Test func routineAndProgressAndCancel() async throws {
        try await withSession { _, r in
            let one = try await DDLGenerator.script(for: .routine(database: "dataarm_shop", name: "price_with_tax", kind: .function), options: DDLOptions(), reader: r)
            #expect(one.contains("DELIMITER //") && one.contains("CREATE FUNCTION `price_with_tax`"))
            let ticks = Counter()
            _ = try await DDLGenerator.script(for: .database("dataarm_shop"), options: DDLOptions(), reader: r) { done, total in ticks.last(done, total) }
            let (done, total) = ticks.value
            #expect(done == total && total >= 10)
            let task = Task { try await DDLGenerator.script(for: .database("dataarm_shop"), options: DDLOptions(), reader: r) }
            task.cancel()
            await #expect(throws: (any Error).self) { try await task.value }
        }
    }

    @Test(.timeLimit(.minutes(2))) func fiveHundredTablesStayFast() async throws {
        try await withSession { s, r in
            let db = scratchName()
            try await scratch(s, db)
            defer { Task { await drop(s, db) } }
            let qc = try await s.makeQueryConnection(database: db)
            for i in 0..<500 { _ = try await qc.run("CREATE TABLE t\(i) (id INT PRIMARY KEY, v VARCHAR(20))", askedBy: .person) }
            await qc.close()
            let clock = ContinuousClock()
            let t0 = clock.now
            let script = try await DDLGenerator.script(for: .database(db), options: DDLOptions(), reader: r)
            let took = clock.now - t0
            print("DDL of 500 tables: \(took)")
            #expect(script.components(separatedBy: "CREATE TABLE IF NOT EXISTS").count - 1 == 500)
            #expect(took < .seconds(30))
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var d = 0, t = 0
    func last(_ done: Int, _ total: Int) { lock.lock(); d = done; t = total; lock.unlock() }
    var value: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (d, t) }
}
