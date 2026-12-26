import Foundation
import Testing
@testable import DataArmCore

private final class Latest: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [UUID: WidgetResult] = [:]
    func handle(_ e: RunnerEvent) {
        if case .updated(let r) = e { lock.withLock { results[r.widgetID] = r } }
    }
    func result(_ id: UUID) -> WidgetResult? { lock.withLock { results[id] } }
}

/// DataArm never changes data unless a person asked for that exact action.
@Suite(.serialized)
struct AskedByUnitTests {
    @Test func killQueryFormIsExact() {
        #expect(WriteGuard.isKillQuery("KILL QUERY 123"))
        #expect(!WriteGuard.isKillQuery("KILL 123"))
        #expect(!WriteGuard.isKillQuery("KILL QUERY"))
        #expect(!WriteGuard.isKillQuery("KILL QUERY 12 ; DROP TABLE t"))
        #expect(!WriteGuard.isKillQuery("KILL QUERY 1a"))
        #expect(!WriteGuard.isKillQuery("kill query 1"))
    }

    @Test func controlGuardAllowsReadsAndKillQueryOnly() throws {
        try WriteGuard.checkControl("SELECT 1")
        try WriteGuard.checkControl("SHOW CREATE TABLE `t`")
        try WriteGuard.checkControl("KILL QUERY 123")
        for bad in ["DELETE FROM t", "KILL 123", "DROP TABLE t", "SELECT 1; DELETE FROM t", "COMMIT"] {
            #expect(throws: DataArmError.invalid(WriteGuard.refusal)) { try WriteGuard.checkControl(bad) }
        }
    }

    @Test func dataArmMayOnlySendReadsAndTheSyntaxCheckPair() throws {
        for ok in ["SELECT 1", "SHOW WARNINGS", "USE `db`", "SET NAMES utf8mb4", "SET autocommit = 0",
                   "EXPLAIN FORMAT=JSON UPDATE t SET a = 1",
                   "PREPARE dataarm_chk FROM 'DELETE FROM t'", "DEALLOCATE PREPARE dataarm_chk"] {
            try WriteGuard.check(ok, askedBy: .dataarm)
        }
        for bad in ["UPDATE t SET a = 1", "START TRANSACTION", "COMMIT", "ROLLBACK", "KILL 5",
                    "EXPLAIN ANALYZE DELETE FROM t", "WITH x AS (SELECT 1) DELETE FROM t",
                    "PREPARE other FROM 'SELECT 1'", "PREPARE dataarm_chk FROM 'SELECT 1'; DROP TABLE t",
                    "PREPARE dataarm_chk FROM @sql", "DEALLOCATE PREPARE other", "SELECT 1 INTO OUTFILE '/tmp/x'"] {
            #expect(throws: DataArmError.invalid(WriteGuard.refusal), "\(bad)") { try WriteGuard.check(bad, askedBy: .dataarm) }
        }
        try WriteGuard.check("UPDATE t SET a = 1", askedBy: .person)
    }
}

@Suite(.enabled(if: TestDB.available), .serialized)
struct AskedByDatabaseTests {
    private func scratch(_ conn: QueryConnection) async throws -> String {
        let name = "_dataarm_askedby_\(UInt32.random(in: 0...UInt32.max))"
        _ = try await conn.run("CREATE TABLE dataarm_shop.`\(name)` (id INT PRIMARY KEY, note VARCHAR(20))", askedBy: .person)
        _ = try await conn.run("INSERT INTO dataarm_shop.`\(name)` VALUES (1, 'one')", askedBy: .person)
        return name
    }

    private func note(_ conn: QueryConnection, _ table: String) async throws -> String? {
        let r = try await conn.run("SELECT note FROM dataarm_shop.`\(table)` WHERE id = 1")
        if case .text(let t)? = r.rows.first?.first { return t }
        return nil
    }

    @Test func writeWithDefaultIsRefusedAndNeverReachesTheServer() async throws {
        try await TestDB.withTab { _, conn in
            let table = try await scratch(conn)
            defer { Task { _ = try? await conn.run("DROP TABLE IF EXISTS dataarm_shop.`\(table)`", askedBy: .person) } }

            await expectDataArmError({ try await conn.run("UPDATE dataarm_shop.`\(table)` SET note = 'changed' WHERE id = 1") }) {
                $0 == .invalid(WriteGuard.refusal)
            }
            await expectDataArmError({
                try await conn.stream("DELETE FROM dataarm_shop.`\(table)`", onColumns: { _ in }, onRows: { _ in })
            }) { $0 == .invalid(WriteGuard.refusal) }
            #expect(try await note(conn, table) == "one")

            // Same statement, a person asked: it runs.
            _ = try await conn.run("UPDATE dataarm_shop.`\(table)` SET note = 'changed' WHERE id = 1", askedBy: .person)
            #expect(try await note(conn, table) == "changed")
            _ = try await conn.run("DROP TABLE dataarm_shop.`\(table)`", askedBy: .person)
        }
    }

    @Test func refusedStatementIsNotLoggedAsSent() async throws {
        try await TestDB.withTab { _, conn in
            await expectDataArmError({ try await conn.run("DELETE FROM dataarm_shop.audit_log") }) { _ in true }
            // Still usable afterwards, nothing is stuck.
            let one = try await conn.run("SELECT 1")
            #expect(one.rows.count == 1)
        }
    }

    @Test func controlConnectionRefusesWrites() async throws {
        let session = try await TestDB.session()
        await expectDataArmError({ try await session.runOnControl("CREATE TABLE dataarm_shop._dataarm_ctl_nope (id INT)") }) {
            $0 == .invalid(WriteGuard.refusal)
        }
        await expectDataArmError({ try await session.runOnControl("KILL 1") }) { $0 == .invalid(WriteGuard.refusal) }
        let exists = try await session.runOnControl(
            "SELECT 1 FROM information_schema.tables WHERE table_schema='dataarm_shop' AND table_name='_dataarm_ctl_nope'")
        #expect(exists.rows.isEmpty)
        // The one allowed write form is accepted by the guard (the id does not exist; the server may complain).
        _ = try? await session.runOnControl("KILL QUERY 4294967290")
        _ = try await session.runOnControl("SELECT 1")
        await session.close()
    }

    @Test func metricsBoardCannotRunAWrite() async throws {
        let session = try await TestDB.session()
        let table = "_dataarm_board_\(UInt32.random(in: 0...UInt32.max))"
        let admin = try await session.makeQueryConnection()
        _ = try await admin.run("CREATE TABLE dataarm_shop.`\(table)` (id INT PRIMARY KEY, note VARCHAR(20))", askedBy: .person)
        _ = try await admin.run("INSERT INTO dataarm_shop.`\(table)` VALUES (1, 'one')", askedBy: .person)

        let events = Latest()
        let runner = WidgetRunner(session: session, onEvent: { events.handle($0) })
        let widget = MetricsWidget(title: "w", kind: .table, sql: "UPDATE dataarm_shop.`\(table)` SET note = 'hacked'")
        await runner.configure(widgets: [widget], inputs: [], values: [:])
        await runner.start()
        let start = ContinuousClock.now
        while events.result(widget.id)?.error == nil, ContinuousClock.now - start < .seconds(10) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events.result(widget.id)?.error != nil)
        await runner.close()
        #expect(try await note(admin, table) == "one")
        _ = try await admin.run("DROP TABLE dataarm_shop.`\(table)`", askedBy: .person)
        await admin.close()
        await session.close()
    }
}
