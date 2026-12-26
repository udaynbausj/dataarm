import Foundation
import Testing
@testable import DataArmCore

/// Manual commit mode: autocommit is off, so the first SELECT opens a transaction and later SELECTs read the
/// same snapshot. These tests drive a connection the way the console's runner does: the tracker decides,
/// and a plain read with nothing pending is followed by a quiet COMMIT.
private final class ManualConsole {
    let conn: QueryConnection
    var tracker = TransactionTracker()
    private(set) var quietCommits = 0

    init(_ conn: QueryConnection) { self.conn = conn }

    func start() async throws { _ = try await conn.run("SET autocommit = 0") }

    /// Runs one statement as the person's; `ranAt` is when the statement ran.
    @discardableResult
    func run(_ sql: String, at ranAt: Date = Date(), quiet: Bool = true) async throws -> (StatementResult, TransactionTracker.Step) {
        let r = try await conn.run(sql, askedBy: .person)
        let step = tracker.after(sql, ranAt: ranAt)
        if quiet, step.endQuietly {
            try await conn.endReadSnapshot()
            quietCommits += 1
            tracker.reset()
        }
        return (r, step)
    }

    func count(_ table: String = "t", quiet: Bool = true) async throws -> String? {
        let (r, _) = try await run("SELECT COUNT(*) FROM \(table)", quiet: quiet)
        if case .text(let s)? = r.rows.first?.first { return s }
        return nil
    }
}

private func countOf(_ c: QueryConnection, _ table: String = "t") async throws -> String? {
    let r = try await c.run("SELECT COUNT(*) FROM \(table)")
    if case .text(let s)? = r.rows.first?.first { return s }
    return nil
}

@Suite(.enabled(if: TestDB.available))
struct SnapshotTests {
    /// A scratch database with table t holding two rows, a reader tab and a second connection that writes.
    private func withTable(_ body: (Session, QueryConnection, QueryConnection) async throws -> Void) async throws {
        try await TestDB.withScratchDatabase { session, tab, _ in
            _ = try await tab.run("CREATE TABLE t (id INT PRIMARY KEY, v INT)", askedBy: .person)
            _ = try await tab.run("INSERT INTO t VALUES (1, 10), (2, 20)", askedBy: .person)
            let reader = try await session.makeQueryConnection()
            try await reader.use(database: await tab.currentDatabase!)
            try await body(session, reader, tab)
        }
    }

    /// The bug: with autocommit off and no COMMIT, a second read does not see a row another connection added.
    @Test func withoutTheQuietCommitReadsAreFrozen() async throws {
        try await withTable { _, reader, writer in
            _ = try await reader.run("SET autocommit = 0")
            let first = try await countOf(reader)
            _ = try await writer.run("INSERT INTO t VALUES (3, 30)", askedBy: .person)
            let second = try await countOf(reader)
            print("MEASURED frozen read: first \(first ?? "nil"), second \(second ?? "nil"), writer sees \(try await countOf(writer) ?? "nil")")
            #expect(first == "2" && second == "2")
            #expect(await reader.inTransaction)
            _ = try await reader.run("COMMIT", askedBy: .person)
            #expect(try await countOf(reader) == "3")
        }
    }

    /// The fix: a plain read with nothing pending is followed by a quiet COMMIT, so the next read is current.
    @Test func plainReadEndsItsTransaction() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            let first = try await c.count()
            #expect(await reader.inTransaction == false)
            _ = try await writer.run("INSERT INTO t VALUES (3, 30)", askedBy: .person)
            let second = try await c.count()
            print("MEASURED manual mode with the quiet commit: first \(first ?? "nil"), second \(second ?? "nil")")
            #expect(first == "2" && second == "3")
            #expect(c.quietCommits == 2 && !c.tracker.isOpen)
        }
    }

    @Test func pendingChangesKeepReadsInsideTheTransaction() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            let (_, update) = try await c.run("UPDATE t SET v = 11 WHERE id = 1")
            #expect(c.tracker.hasChanges && !update.endQuietly)
            let (r, step) = try await c.run("SELECT v FROM t WHERE id = 1")
            #expect(r.rows == [[.text("11")]])           // sees its own uncommitted change
            #expect(!step.endQuietly && step.frozenSince != nil)
            let other = try await writer.run("SELECT v FROM t WHERE id = 1")
            #expect(other.rows == [[.text("10")]])        // nobody else does
            #expect(c.quietCommits == 0 && c.tracker.hasChanges)
            _ = try await c.run("COMMIT")
            #expect(try await writer.run("SELECT v FROM t WHERE id = 1").rows == [[.text("11")]])
        }
    }

    /// The snapshot is taken by the first read, not by the first statement: this is why the note names the first read.
    @Test func theSnapshotStartsAtTheFirstReadNotTheFirstWrite() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            try await c.run("UPDATE t SET v = 11 WHERE id = 1")
            _ = try await writer.run("INSERT INTO t VALUES (3, 30)", askedBy: .person)
            #expect(try await c.count() == "3")           // committed after the UPDATE, before the first read
            _ = try await writer.run("INSERT INTO t VALUES (4, 40)", askedBy: .person)
            #expect(try await c.count() == "3")           // after the first read: frozen
            try await c.run("ROLLBACK")
        }
    }

    @Test func rollbackAfterChangesStillWorks() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            try await c.run("UPDATE t SET v = 99 WHERE id = 2")
            try await c.run("SELECT v FROM t WHERE id = 2")
            try await c.run("ROLLBACK")
            #expect(!c.tracker.isOpen && !c.tracker.hasChanges)
            #expect(try await writer.run("SELECT v FROM t WHERE id = 2").rows == [[.text("20")]])
            let (r, _) = try await c.run("SELECT v FROM t WHERE id = 2")
            #expect(r.rows == [[.text("20")]])
        }
    }

    @Test func explicitBeginKeepsTheSnapshotAndSaysSince() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            try await c.run("BEGIN", at: t0)
            let (r1, s1) = try await c.run("SELECT COUNT(*) FROM t", at: t0 + 5)
            _ = try await writer.run("INSERT INTO t VALUES (3, 30)", askedBy: .person)
            let (r2, s2) = try await c.run("SELECT COUNT(*) FROM t", at: t0 + 60)
            #expect(r1.rows == [[.text("2")]] && r2.rows == [[.text("2")]])
            #expect(!s1.endQuietly && !s2.endQuietly)
            #expect(s2.frozenSince == t0 + 5)             // the first read took the snapshot
            #expect(c.quietCommits == 0 && c.tracker.openedByPerson)
            try await c.run("COMMIT")
            #expect(try await c.count() == "3")
        }
    }

    @Test func startTransactionAndSetAutocommitAreThePersons() async throws {
        try await withTable { _, reader, _ in
            let c = ManualConsole(reader)
            try await c.start()
            try await c.run("START TRANSACTION")
            try await c.run("SELECT 1 FROM t LIMIT 1")
            let inTx = await reader.inTransaction
            #expect(c.tracker.openedByPerson && c.quietCommits == 0 && inTx)
            try await c.run("ROLLBACK")
            #expect(!c.tracker.openedByPerson)
            try await c.run("SELECT 1 FROM t LIMIT 1")
            #expect(c.quietCommits == 1)
        }
    }

    @Test func savepointRollbackKeepsPendingChanges() async throws {
        try await withTable { _, reader, writer in
            let c = ManualConsole(reader)
            try await c.start()
            try await c.run("UPDATE t SET v = 12 WHERE id = 1")
            try await c.run("SAVEPOINT a")
            try await c.run("UPDATE t SET v = 13 WHERE id = 1")
            try await c.run("ROLLBACK TO SAVEPOINT a")
            #expect(c.tracker.isOpen && c.tracker.hasChanges)
            try await c.run("SELECT v FROM t WHERE id = 1")
            #expect(c.quietCommits == 0)
            #expect(try await writer.run("SELECT v FROM t WHERE id = 1").rows == [[.text("10")]])
            try await c.run("ROLLBACK")
        }
    }

    @Test func quietCommitSendsNothingWhenNoTransactionIsOpen() async throws {
        try await withTable { _, reader, _ in
            _ = try await reader.run("SELECT 1")
            #expect(await reader.inTransaction == false)
            try await reader.endReadSnapshot() // no-op, no error
            _ = try await reader.run("SET autocommit = 0")
            _ = try await reader.run("SELECT COUNT(*) FROM t")
            #expect(await reader.inTransaction)
            try await reader.endReadSnapshot()
            #expect(await reader.inTransaction == false)
        }
    }

    @Test func lockingReadKeepsTheTransactionOpen() async throws {
        try await withTable { _, reader, _ in
            let c = ManualConsole(reader)
            try await c.start()
            for sql in ["SELECT * FROM t WHERE id = 1 FOR UPDATE", "SELECT GET_LOCK('dataarm_snap', 0)"] {
                try await c.run(sql)
                #expect(c.quietCommits == 0 && c.tracker.isOpen, "\(sql)")
                try await c.run("ROLLBACK")
            }
        }
    }

    /// A read-only connection runs `SET SESSION TRANSACTION READ ONLY` but keeps autocommit on: no snapshot is held.
    @Test func readOnlyConnectionHoldsNoSnapshot() async throws {
        try await withTable { _, _, writer in
            let db = try #require(await writer.currentDatabase)
            let session = try await TestDB.session(readOnly: true)
            defer { Task { await session.close() } }
            let ro = try await session.makeQueryConnection()
            try await ro.use(database: db)
            let first = try await countOf(ro)
            #expect(await ro.inTransaction == false)
            _ = try await writer.run("INSERT INTO t VALUES (3, 30)", askedBy: .person)
            let second = try await countOf(ro)
            #expect(first == "2" && second == "3")
        }
    }

    // MARK: Reconnect note

    @Test func aReopenedConnectionIsReportedOnce() async throws {
        try await TestDB.withTab { session, tab in
            await tab.setIdlePingAfter(.zero)
            _ = try await tab.run("SELECT 1")
            #expect(await tab.takeReopenNotice() == false)
            let oldID = await tab.connectionID
            let killer = try await session.makeQueryConnection()
            _ = try await killer.run("KILL \(oldID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            let r = try await tab.run("SELECT 2")
            #expect(r.rows == [[.text("2")]])
            #expect(await tab.connectionID != oldID)
            #expect(await tab.takeReopenNotice() == true)
            #expect(await tab.takeReopenNotice() == false)
            _ = try await tab.run("SELECT 3")
            #expect(await tab.takeReopenNotice() == false)
        }
    }

    @Test func ensureLiveReopensBeforeTheNextStatement() async throws {
        try await TestDB.withTab { session, tab in
            await tab.setIdlePingAfter(.zero)
            let oldID = await tab.connectionID
            let killer = try await session.makeQueryConnection()
            _ = try await killer.run("KILL \(oldID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            try await tab.ensureLive()
            #expect(await tab.connectionID != oldID)
            #expect(await tab.takeReopenNotice() == true)
        }
    }

    @Test func aDeadConnectionWithATransactionOpenStillRaisesTheError() async throws {
        try await TestDB.withScratchDatabase { session, tab, _ in
            await tab.setIdlePingAfter(.zero)
            _ = try await tab.run("CREATE TABLE t (id INT)", askedBy: .person)
            _ = try await tab.run("SET autocommit = 0")
            _ = try await tab.run("SELECT COUNT(*) FROM t")
            let killer = try await session.makeQueryConnection()
            _ = try await killer.run("KILL \(await tab.connectionID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            await expectDataArmError({ try await tab.run("SELECT 1") }) {
                if case .connectionLost = $0 { return true }
                return false
            }
            #expect(await tab.takeReopenNotice() == false)
        }
    }
}
