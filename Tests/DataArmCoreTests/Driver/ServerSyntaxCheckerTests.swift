import Foundation
import Testing
@testable import DataArmCore

/// Pure parts: no database.
@Suite struct ServerSyntaxCheckerReadingTests {
    func v(_ code: Int, _ msg: String, _ text: String) -> ServerSyntaxChecker.Verdict? {
        ServerSyntaxChecker.verdict(code: code, message: msg, text: text)
    }
    func slice(_ s: String, _ r: NSRange) -> String { (s as NSString).substring(with: r) }

    @Test func parseNear() {
        let m = "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near ''it''s' at line 3"
        let p = ServerSyntaxChecker.parseNear(m)
        #expect(p?.near == "'it''s" && p?.line == 3)
        #expect(ServerSyntaxChecker.parseNear("no such thing") == nil)
    }

    @Test func cannotBePreparedAndOtherCodesAreNotFindings() {
        #expect(v(1295, "This command is not supported in the prepared statement protocol yet", "USE x") == nil)
        #expect(v(1065, "Query was empty", "") == nil)
        #expect(v(1213, "Deadlock", "SELECT 1") == nil)
    }

    @Test func skipRules() {
        func skip(_ s: String) -> Bool { ServerSyntaxChecker.shouldSkip(s, firstWord: ServerSyntaxChecker.firstWord(of: s)) }
        #expect(skip("USE db"))
        #expect(skip("DELIMITER //"))
        #expect(skip("SELECT * FROM t WHERE a = ?"))
        #expect(skip("SELECT :name"))
        #expect(skip("CREATE PROCEDURE p() BEGIN SELECT 1; END"))
        #expect(skip("CREATE DEFINER=`root`@`%` FUNCTION f() RETURNS INT RETURN 1"))
        #expect(skip("-- only a comment"))
        #expect(skip("SELECT '" + String(repeating: "x", count: 100_001) + "'"))
        #expect(!skip("SELECT @a := 1"))
        #expect(!skip("CREATE TABLE t (a INT)"))
        #expect(!skip("(SELECT 1) UNION (SELECT 2)"))
        #expect(!skip("DROP TABLE x"))
        #expect(ServerSyntaxChecker.firstWord(of: "(select 1)") == "SELECT")
        #expect(ServerSyntaxChecker.useTarget("USE `my``db`") == "my`db")
        #expect(ServerSyntaxChecker.useTarget("USE dataarm_shop") == "dataarm_shop")
    }

    @Test func syntaxEndOfStatement() {
        let t = "SELECT * FROM orders WHERE"
        let r = v(1064, "x; right syntax to use near '' at line 1", t)
        #expect(r.map { slice(t, $0.range) } == "WHERE")
        #expect(r?.message == "Unexpected end of statement")
    }

    @Test func syntaxNearTextAtSuffix() {
        let t = "SELEC * FROM orders"
        let r = v(1064, "x; right syntax to use near 'SELEC * FROM orders' at line 1", t)
        #expect(r.map { slice(t, $0.range) } == "SELEC")
    }

    @Test func syntaxTruncatedNearTextFindsLine() {
        let t = "SELECT 1,\n  2,\n  oops oops_more_text_that_the_server_cut_off  and more"
        let r = v(1064, "x; right syntax to use near 'oops oops_more_text_that_the_server' at line 3", t)
        #expect(r.map { slice(t, $0.range) } == "oops")
    }

    @Test func syntaxNearTextNotFoundMarksLine() {
        let t = "SELECT 1,\n  2 3\n"
        let r = v(1064, "x; right syntax to use near 'zzz' at line 2", t)
        #expect(r.map { slice(t, $0.range) } == "  2 3")
    }

    @Test func syntaxWithoutNearMarksWholeStatement() {
        let t = "SELECT 1 2"
        #expect(v(1064, "weird", t)?.range == NSRange(location: 0, length: 10))
    }

    @Test func unknownTableMarksTheTableNotAnEarlierWord() {
        let t = "SELECT nope.a FROM customers JOIN nope ON 1"
        let r = v(1146, "Table 'dataarm_shop.nope' doesn't exist", t)
        #expect(r?.range.location == 34)
    }

    @Test func unknownTableInBackticksAndQualified() {
        let t = "SELECT 1 FROM `dataarm_shop`.`Nope`"
        let r = v(1146, "Table 'dataarm_shop.Nope' doesn't exist", t)
        #expect(r.map { slice(t, $0.range) } == "`Nope`")
    }

    @Test func unknownColumnWithQualifier() {
        let t = "SELECT id, o.nocol, nocol FROM orders o"
        let r = v(1054, "Unknown column 'o.nocol' in 'field list'", t)
        #expect(r.map { slice(t, $0.range) } == "nocol" && r?.range.location == 13)
    }

    @Test func nameNotInTextMarksWholeStatement() {
        let t = "SELECT * FROM v"
        let r = v(1146, "Table 'dataarm_shop.hidden' doesn't exist", t)
        #expect(r?.range == NSRange(location: 0, length: 15))
    }

    @Test func unknownRoutine() {
        let t = "SELECT 1 + foo(2)"
        let r = v(1305, "FUNCTION dataarm_shop.foo does not exist", t)
        #expect(r.map { slice(t, $0.range) } == "foo")
    }
}

/// Against the Docker database.
@Suite(.enabled(if: TestDB.available))
struct ServerSyntaxCheckerTests {
    /// A checker on its own connection, as the app will use it.
    func withChecker<T>(database: String? = "dataarm_shop", readOnly: Bool = false,
                        _ body: (ServerSyntaxChecker, QueryConnection, Session) async throws -> T) async throws -> T {
        try await TestDB.withTab(database: database, readOnly: readOnly) { session, tab in
            try await body(ServerSyntaxChecker(connection: tab), tab, session)
        }
    }

    func slice(_ s: String, _ r: NSRange) -> String { (s as NSString).substring(with: r) }

    @Test func typoKeyword() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELEC * FROM orders"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.count == 1)
            #expect(r.first?.code == 1064 && r.first?.severity == .error)
            #expect(slice(sql, try #require(r.first).range) == "SELEC")
        }
    }

    @Test func missingComma() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT id total FROM orders o WHERE"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.count == 1)
            // `SELECT id total FROM orders o WHERE` stops at the end; MySQL reports the end.
            #expect(slice(sql, try #require(r.first).range) == "WHERE")

            let sql2 = "SELECT id,, total FROM orders"
            let r2 = try await c.check(script: sql2, database: "dataarm_shop")
            #expect(r2.count == 1 && slice(sql2, r2[0].range) == ",")
        }
    }

    @Test func unknownTable() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT * FROM missing_table"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.count == 1 && r[0].code == 1146 && r[0].severity == .error)
            #expect(slice(sql, r[0].range) == "missing_table")
        }
    }

    @Test func unknownColumn() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT o.nocol FROM orders o"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.count == 1 && r[0].code == 1054)
            #expect(slice(sql, r[0].range) == "nocol")
        }
    }

    @Test func unknownDatabaseAndAmbiguousColumn() async throws {
        try await withChecker { c, _, _ in
            let a = "SELECT 1 FROM nodb.t"
            let ra = try await c.check(script: a, database: "dataarm_shop")
            #expect(ra.first?.code == 1049 && ra.first.map { slice(a, $0.range) } == "nodb")
            let b = "SELECT id FROM orders o JOIN customers c ON o.customer_id = c.id"
            let rb = try await c.check(script: b, database: "dataarm_shop")
            #expect(rb.first?.code == 1052 && rb.first.map { slice(b, $0.range) } == "id")
        }
    }

    @Test func errorOnLineThreeOfMultiLineStatement() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT id,\n       total\nFROM orders\nWHERE id = = 3\nLIMIT 1"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.count == 1)
            let range = try #require(r.first).range
            let lineStart = (sql as NSString).range(of: "WHERE").location
            #expect(range.location > lineStart && range.location < lineStart + 12)
            #expect(slice(sql, range) == "=")
        }
    }

    @Test func errorOnThirdLine() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT 1\n  FROM orders\n  WHERE id = = 3"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            let range = try #require(r.first).range
            let line3 = (sql as NSString).range(of: "  WHERE").location
            #expect(range.location >= line3)
        }
    }

    @Test func correctStatementsGiveNothing() async throws {
        try await withChecker { c, _, _ in
            let good = [
                "SELECT * FROM orders WHERE id = 1", "SELECT COUNT(*) FROM customers c JOIN orders o ON o.customer_id = c.id",
                "WITH x AS (SELECT 1 AS a) SELECT * FROM x", "SELECT @a := 1, @a + 1", "SHOW TABLES",
                "DROP TABLE IF EXISTS never_existed", "SET @x = 5", "EXPLAIN SELECT * FROM orders",
                "SELECT 'it''s' AS s", "(SELECT 1) UNION (SELECT 2)", "UPDATE orders SET status = status WHERE id = -1",
            ]
            for sql in good {
                let r = try await c.check(script: sql, database: "dataarm_shop")
                #expect(r.isEmpty, "\(sql) -> \(r)")
            }
        }
    }

    @Test func statementsMySQLCannotPrepareGiveNothing() async throws {
        try await withChecker { c, _, _ in
            let list = ["USE dataarm_shop", "BEGIN", "LOCK TABLES orders READ", "CREATE PROCEDURE pz() SELECT 1",
                        "CREATE TRIGGER tz BEFORE INSERT ON orders FOR EACH ROW SET NEW.id = NEW.id",
                        "SELECT * FROM orders WHERE id = ?", ""]
            for sql in list {
                let r = try await c.check(script: sql, database: "dataarm_shop")
                #expect(r.isEmpty, "\(sql) -> \(r)")
            }
        }
    }

    @Test func multiStatementScriptMarksOnlyTheBrokenOne() async throws {
        try await withChecker { c, _, _ in
            let script = "SELECT 1;\nSELECT * FROM customers;\n\nSELECT * FORM orders;\n-- note\nSELECT 2;\nSELECT * FROM nothing_here;"
            let r = try await c.check(script: script, database: "dataarm_shop")
            #expect(r.count == 2)
            #expect(slice(script, r[0].range) == "orders" || slice(script, r[0].range) == "FORM" || r[0].code == 1064)
            let first = script.range(of: "FORM")!
            let formStart = script.utf16.distance(from: script.utf16.startIndex, to: first.lowerBound.samePosition(in: script.utf16)!)
            // The error is at or after FORM and inside the second broken statement.
            #expect(r[0].range.location >= formStart && r[0].range.location < formStart + 12)
            #expect(r[1].code == 1146 && slice(script, r[1].range) == "nothing_here")
        }
    }

    @Test func unicodeBeforeTheErrorKeepsUTF16Offsets() async throws {
        try await withChecker { c, _, _ in
            let script = "SELECT '🙂🙂 café', 1;\nSELECT 'ünï 🚀' AS x FORM orders;"
            let r = try await c.check(script: script, database: "dataarm_shop")
            #expect(r.count == 1)
            let got = slice(script, try #require(r.first).range)
            #expect(got == "orders" || got == "FORM")
            #expect(r[0].range.location >= (script as NSString).range(of: "FORM").location)
        }
    }

    @Test func prepareNeverRunsDropOrDelete() async throws {
        try await TestDB.withScratchDatabase { session, tab, db in
            _ = try await tab.run("CREATE TABLE scratch (id INT PRIMARY KEY, v VARCHAR(10))", askedBy: .person)
            _ = try await tab.run("INSERT INTO scratch VALUES (1,'a'),(2,'b')", askedBy: .person)
            let checkConn = try await session.makeQueryConnection()
            let c = ServerSyntaxChecker(connection: checkConn)
            let script = "DROP TABLE scratch;\nDELETE FROM scratch;\nUPDATE scratch SET v = 'z';\nTRUNCATE TABLE scratch;\nINSERT INTO scratch VALUES (3,'c');\nALTER TABLE scratch ADD COLUMN w INT;\nDROP DATABASE `\(db)`"
            let r = try await c.check(script: script, database: db)
            #expect(r.isEmpty, "\(r)")
            let rows = try await tab.run("SELECT id, v FROM scratch ORDER BY id")
            #expect(rows.rows.count == 2)
            #expect(rows.rows[0] == [.text("1"), .text("a")])
            let cols = try await tab.run("SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = '\(db)' AND table_name = 'scratch'")
            #expect(cols.rows[0] == [.text("2")])
            await checkConn.close()
        }
    }

    @Test func worksOnAReadOnlySession() async throws {
        try await withChecker(readOnly: true) { c, conn, _ in
            // The session really is read-only.
            await expectDataArmError({ try await conn.run("CREATE TABLE dataarm_should_not_exist (a INT)", askedBy: .person) }) { _ in true }
            let r = try await c.check(script: "DELETE FROM orders WHERE id = -1;\nSELEC 1;\nSELECT * FROM nada", database: "dataarm_shop")
            #expect(r.count == 2)
            #expect(r.map(\.code) == [1064, 1146])
        }
    }

    @Test func leavesNoPreparedStatementBehind() async throws {
        try await withChecker { c, conn, _ in
            _ = try await c.check(script: "SELECT 1;\nSELECT * FROM orders;\nSELEC 1;", database: "dataarm_shop")
            // The name is free: DEALLOCATE finds nothing.
            await expectDataArmError({ try await conn.run("DEALLOCATE PREPARE dataarm_chk", askedBy: .person) }) {
                if case .server(let code, _, _) = $0 { code == 1243 } else { false }
            }
            // Other tests share the server, so look only at this connection's own handles.
            let n = try await conn.run("""
                SELECT COUNT(*) FROM performance_schema.prepared_statements_instances
                WHERE owner_thread_id = (SELECT THREAD_ID FROM performance_schema.threads WHERE PROCESSLIST_ID = CONNECTION_ID())
                """)
            #expect(n.rows.first?.first == .text("0"))
        }
    }

    @Test func followsTheTabsDatabase() async throws {
        try await withChecker(database: nil) { c, conn, _ in
            let sql = "SELECT * FROM orders"
            let withDB = try await c.check(script: sql, database: "dataarm_shop")
            #expect(withDB.isEmpty)
            #expect(await conn.currentDatabase == "dataarm_shop")
            // No database selected: the table is unknown.
            _ = try await conn.run("CREATE DATABASE IF NOT EXISTS dataarm_chk_other", askedBy: .person)
            let other = try await c.check(script: sql, database: "dataarm_chk_other")
            _ = try await conn.run("DROP DATABASE dataarm_chk_other", askedBy: .person)
            #expect(other.count == 1 && other[0].code == 1146)
        }
    }

    @Test func useInsideScriptMovesLaterStatements() async throws {
        try await withChecker(database: "dataarm_shop") { c, conn, _ in
            _ = try await conn.run("CREATE DATABASE IF NOT EXISTS dataarm_chk_use", askedBy: .person)
            _ = try await conn.run("CREATE TABLE IF NOT EXISTS dataarm_chk_use.only_here (a INT)", askedBy: .person)
            let script = "USE dataarm_chk_use;\nSELECT a FROM only_here;\nSELECT * FROM orders;"
            let r = try await c.check(script: script, database: "dataarm_shop")
            _ = try await conn.run("DROP DATABASE dataarm_chk_use", askedBy: .person)
            #expect(r.count == 1 && r[0].code == 1146)
            #expect(slice(script, r[0].range) == "orders")
        }
    }

    @Test func tablesCreatedEarlierInTheScriptOnlyWarn() async throws {
        try await withChecker { c, _, _ in
            let script = "CREATE TABLE brand_new_tbl (a INT);\nSELECT a FROM brand_new_tbl;\nSELEC 1;"
            let r = try await c.check(script: script, database: "dataarm_shop")
            #expect(r.count == 2)
            #expect(r[0].code == 1146 && r[0].severity == .warning)
            #expect(r[1].code == 1064 && r[1].severity == .error)
        }
    }

    @Test func onlyChangedStatementsCostARoundTrip() async throws {
        try await withChecker { c, _, _ in
            var parts: [String] = []
            for i in 0..<500 { parts.append("SELECT \(i) FROM orders WHERE id = \(i)") }
            let script = parts.joined(separator: ";\n") + ";"
            _ = try await c.check(script: script, database: "dataarm_shop")
            #expect(await c.cachedStatementCount == 500)

            // Second run: all cached, so fast even with 500 statements.
            let t0 = ContinuousClock.now
            let r = try await c.check(script: script, database: "dataarm_shop")
            let cachedTime = ContinuousClock.now - t0
            #expect(r.isEmpty)
            #expect(cachedTime < .milliseconds(150), "cached run took \(cachedTime)")

            // Edit one statement: one new entry only.
            let edited = script.replacingOccurrences(of: "WHERE id = 250", with: "WHERE id = 250 AND")
            let r2 = try await c.check(script: edited, database: "dataarm_shop")
            #expect(await c.cachedStatementCount == 501)
            #expect(r2.count == 1 && r2[0].code == 1064)
        }
    }

    @Test func cacheIsPerDatabase() async throws {
        try await withChecker { c, conn, _ in
            _ = try await conn.run("CREATE DATABASE IF NOT EXISTS dataarm_chk_cache", askedBy: .person)
            _ = try await c.check(script: "SELECT * FROM orders", database: "dataarm_shop")
            let r = try await c.check(script: "SELECT * FROM orders", database: "dataarm_chk_cache")
            _ = try await conn.run("DROP DATABASE dataarm_chk_cache", askedBy: .person)
            #expect(r.count == 1 && r[0].code == 1146)
        }
    }

    @Test func nameAnswersExpireButSyntaxAnswersDoNot() async throws {
        try await withChecker { c, conn, _ in
            await c.setNameAnswerLifetime(.milliseconds(50))
            let sql = "SELECT * FROM appears_later"
            let first = try await c.check(script: sql, database: "dataarm_shop")
            #expect(first.first?.code == 1146)
            _ = try await conn.run("CREATE TABLE appears_later (a INT)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(120))
            let second = try await c.check(script: sql, database: "dataarm_shop")
            _ = try await conn.run("DROP TABLE appears_later", askedBy: .person)
            #expect(second.isEmpty)
        }
    }

    @Test func clearCache() async throws {
        try await withChecker { c, _, _ in
            _ = try await c.check(script: "SELECT 1", database: "dataarm_shop")
            #expect(await c.cachedStatementCount == 1)
            await c.clearCache()
            #expect(await c.cachedStatementCount == 0)
        }
    }

    @Test func newerCheckSupersedesOlderBetweenStatements() async throws {
        try await withChecker { c, _, _ in
            var parts: [String] = []
            for i in 0..<400 { parts.append("SELECT \(i) FROM orders WHERE id = \(i)") }
            let big = StatementSplitter.split(parts.joined(separator: ";\n"))
            let old = Task { try await c.check(big, database: "dataarm_shop") }
            try await Task.sleep(for: .milliseconds(20))
            let newer = try await c.check(StatementSplitter.split("SELEC 1"), database: "dataarm_shop")
            #expect(newer.count == 1)
            await expectDataArmError({ try await old.value }) { if case .cancelled = $0 { true } else { false } }
            // Only part of the big script was looked at.
            #expect(await c.cachedStatementCount < 400)
        }
    }

    @Test func cancellingTheTaskStopsIt() async throws {
        try await withChecker { c, conn, _ in
            var parts: [String] = []
            for i in 0..<400 { parts.append("SELECT \(i) FROM orders WHERE id = \(i)") }
            let big = StatementSplitter.split(parts.joined(separator: ";\n"))
            let task = Task { try await c.check(big, database: "dataarm_shop") }
            try await Task.sleep(for: .milliseconds(20))
            task.cancel()
            await expectDataArmError({ try await task.value }) { if case .cancelled = $0 { true } else { false } }
            // The connection still works and no handle is left.
            let r = try await conn.run("SELECT 1")
            #expect(r.rows.count == 1)
            await expectDataArmError({ try await conn.run("DEALLOCATE PREPARE dataarm_chk", askedBy: .person) }) {
                if case .server(let code, _, _) = $0 { code == 1243 } else { false }
            }
        }
    }

    @Test func hugeStatementIsNotSent() async throws {
        try await withChecker { c, _, _ in
            let sql = "SELECT '" + String(repeating: "x", count: 150_000) + "' FORM"
            let r = try await c.check(script: sql, database: "dataarm_shop")
            #expect(r.isEmpty)
            #expect(await c.cachedStatementCount == 0)
        }
    }

    @Test func singleStatementUsesScriptCoordinates() async throws {
        try await withChecker { c, _, _ in
            let script = "SELECT 1;\nSELEC 2;\nSELECT 3;"
            let st = StatementSplitter.split(script)[1]
            let r = try await c.check(st, database: "dataarm_shop")
            #expect(r.count == 1 && slice(script, r[0].range) == "SELEC")
        }
    }
}
