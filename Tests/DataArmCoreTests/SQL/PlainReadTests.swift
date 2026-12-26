import Foundation
import Testing
@testable import DataArmCore

/// `isPlainRead`: a read that cannot change data and takes no lock. Anything unsure is false.
@Suite struct PlainReadTests {
    static let plain: [String] = [
        "SELECT 1", "select * from t", "SELECT   *   FROM   t", "  \n SELECT 1  ", "SELECT 1;", "SELECT 1; SELECT 2",
        "-- note\nSELECT 1", "/* note */ select 1", "# note\nSELECT 1",
        "SELECT COUNT(*), MAX(id), NOW() FROM t GROUP BY a HAVING COUNT(*) > 1 ORDER BY 1 LIMIT 5 OFFSET 2",
        "SELECT * FROM a JOIN b USING (id) WHERE a.id IN (SELECT id FROM c) AND EXISTS (SELECT 1 FROM d)",
        "SELECT * FROM t USE INDEX (idx) WHERE x = 1",
        "SELECT * FROM t PARTITION (p0)",
        "SELECT * FROM (SELECT 1) x",
        "(SELECT 1) UNION (SELECT 2)",
        "SELECT a FROM t UNION ALL SELECT b FROM u",
        "WITH c AS (SELECT 1) SELECT * FROM c",
        "WITH c (a, b) AS (SELECT 1, 2) SELECT * FROM c",
        "WITH RECURSIVE c AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 5) SELECT * FROM c",
        "SELECT id, ROW_NUMBER() OVER (PARTITION BY a ORDER BY b) FROM t",
        "SELECT DENSE_RANK() OVER (ORDER BY a) FROM t",
        "SELECT JSON_EXTRACT(doc, '$.a'), DATE_FORMAT(d, '%Y'), IFNULL(a, 0), CAST(a AS CHAR) FROM t",
        "SELECT * FROM t WHERE name = 'GET_LOCK(x)' AND note = \"FOR UPDATE\"",
        "SELECT `for`, `update` FROM `lock`",
        "SELECT @@autocommit, @@transaction_isolation",
        "SELECT @a := 1",
        "SHOW TABLES", "show databases", "SHOW CREATE TABLE t", "SHOW FULL PROCESSLIST", "SHOW VARIABLES LIKE 'x'",
        "DESCRIBE t", "DESC t", "desc `my table`",
        "EXPLAIN SELECT * FROM t", "EXPLAIN FORMAT=JSON SELECT * FROM t", "EXPLAIN DELETE FROM t",
        "EXPLAIN ANALYZE SELECT * FROM t", "EXPLAIN ANALYZE FORMAT=TREE SELECT * FROM t",
        "USE shop", "use `my db`",
    ]

    static let notPlain: [String] = [
        "SELECT * FROM t FOR UPDATE", "select * from t for update", "SELECT * FROM t FOR  UPDATE NOWAIT",
        "SELECT * FROM t FOR SHARE", "SELECT * FROM t FOR SHARE SKIP LOCKED",
        "SELECT * FROM t LOCK IN SHARE MODE", "select * from t lock   in share mode",
        "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT * FROM t INTO DUMPFILE '/tmp/x'",
        "SELECT a INTO @a FROM t LIMIT 1", "SELECT * FROM t INTO @x", "SELECT 1 INTO @x",
        "WITH c AS (SELECT 1) SELECT * FROM c FOR UPDATE",
        "WITH c AS (SELECT 1) SELECT * INTO @x FROM c",
        "(SELECT 1 FROM t FOR UPDATE)",
        "SELECT GET_LOCK('a', 1)", "select get_lock('a', 1)", "SELECT RELEASE_LOCK('a')", "SELECT RELEASE_ALL_LOCKS()",
        "SELECT IS_FREE_LOCK('a')", "SELECT IS_USED_LOCK('a')",
        "SELECT * FROM t WHERE GET_LOCK('a', 0) = 1",
        "SELECT my_function(1)", "SELECT `my_function`(1)", "SELECT shop.my_function(id) FROM t",
        "SELECT NEXTVAL(seq)",
        "CALL p()", "call p(1)", "CALL shop.p()",
        "INSERT INTO t VALUES (1)", "UPDATE t SET a = 1", "DELETE FROM t", "REPLACE INTO t VALUES (1)",
        "CREATE TABLE x (a INT)", "ALTER TABLE t ADD c INT", "DROP TABLE t", "TRUNCATE t",
        "BEGIN", "START TRANSACTION", "COMMIT", "ROLLBACK", "SAVEPOINT a", "XA START 'x'",
        "SET autocommit = 1", "SET @a = 1", "SET SESSION sql_mode = ''",
        "LOCK TABLES t READ", "UNLOCK TABLES",
        "EXPLAIN ANALYZE SELECT GET_LOCK('a', 1)", "EXPLAIN ANALYZE SELECT * FROM t FOR UPDATE",
        "EXPLAIN ANALYZE DELETE FROM t",
        "WITH c AS (SELECT 1) DELETE FROM t", "WITH c AS (SELECT 1) UPDATE t SET a = 1",
        "TABLE t", "VALUES ROW(1)", "HELP 'x'",
        "", "   ", "-- only a comment", "SELEC 1", "garbage",
        "SELECT 1; UPDATE t SET a = 1", "SELECT 1; SELECT GET_LOCK('a', 1)",
        "SELECT /*!50000 GET_LOCK('a', 1) */ 1",
        "DELIMITER $$\nSELECT 1$$",
    ]

    @Test(arguments: plain) func plain(_ sql: String) {
        #expect(StatementCheck.isPlainRead(sql), "\(sql)")
    }

    @Test(arguments: notPlain) func notPlain(_ sql: String) {
        #expect(!StatementCheck.isPlainRead(sql), "\(sql)")
    }
}

/// What the tracker says after each statement of a console in Manual mode.
@Suite struct TransactionTrackerTests {
    private func run(_ steps: [String], from t: TransactionTracker = TransactionTracker()) -> (TransactionTracker, [TransactionTracker.Step]) {
        var tracker = t
        var out: [TransactionTracker.Step] = []
        for (i, sql) in steps.enumerated() { out.append(tracker.after(sql, ranAt: Date(timeIntervalSince1970: Double(1000 + i)))) }
        return (tracker, out)
    }

    @Test func plainReadWithNothingPendingEndsQuietly() {
        let (t, s) = run(["SELECT 1 FROM t"])
        #expect(s[0].endQuietly && s[0].frozenSince == nil)
        #expect(t.isOpen) // the caller resets after the COMMIT worked
    }

    @Test func writeKeepsReadsInside() {
        let (t, s) = run(["UPDATE t SET a = 1", "SELECT a FROM t", "SHOW TABLES"])
        #expect(t.hasChanges && !s[1].endQuietly && !s[2].endQuietly)
        #expect(s[1].frozenSince == Date(timeIntervalSince1970: 1001)) // first read of the transaction
        #expect(s[2].frozenSince == nil)                               // SHOW is not a SELECT
    }

    @Test func commitAndRollbackEnd() {
        for end in ["COMMIT", "ROLLBACK", "rollback work"] {
            let (t, _) = run(["UPDATE t SET a = 1", end])
            #expect(!t.isOpen && !t.hasChanges, "\(end)")
        }
    }

    @Test func rollbackToSavepointAndChainKeepTheTransaction() {
        for keep in ["ROLLBACK TO SAVEPOINT a", "ROLLBACK TO a", "COMMIT AND CHAIN"] {
            let (t, _) = run(["UPDATE t SET a = 1", keep])
            #expect(t.isOpen && t.hasChanges, "\(keep)")
        }
        let (t, _) = run(["UPDATE t SET a = 1", "COMMIT AND NO CHAIN"])
        #expect(!t.isOpen)
    }

    @Test func personOpenedTransactionsStayOpen() {
        for begin in ["BEGIN", "begin", "START TRANSACTION", "START TRANSACTION READ ONLY", "XA START 'a'", "SET autocommit = 0", "SET @@autocommit = 1"] {
            let (t, s) = run([begin, "SELECT 1 FROM t"])
            #expect(t.openedByPerson && !s[1].endQuietly, "\(begin)")
        }
        let (t, _) = run(["START SLAVE"])
        #expect(!t.openedByPerson) // START SLAVE is not a transaction (it counts as a change, to be safe)
        let (done, _) = run(["BEGIN", "SELECT 1 FROM t", "COMMIT"])
        #expect(!done.openedByPerson && !done.isOpen)
    }

    @Test func consistentSnapshotTakesTheSnapshotAtOnce() {
        let (t, _) = run(["START TRANSACTION WITH CONSISTENT SNAPSHOT"])
        #expect(t.snapshotAt == Date(timeIntervalSince1970: 1000))
    }

    @Test func ddlCommitsOnItsOwn() {
        let (t, s) = run(["UPDATE t SET a = 1", "ALTER TABLE t ADD c INT"])
        #expect(s[1].committedImplicitly && !t.isOpen)
        let (t2, s2) = run(["UPDATE t SET a = 1", "CREATE TEMPORARY TABLE x (a INT)"])
        #expect(!s2[1].committedImplicitly && t2.hasChanges)
    }

    @Test func lockingAndUnknownReadsKeepTheTransaction() {
        for sql in ["SELECT * FROM t FOR UPDATE", "SELECT GET_LOCK('a', 0)", "SELECT f(1)", "CALL p()"] {
            let (_, s) = run([sql])
            #expect(!s[0].endQuietly, "\(sql)")
        }
        let (_, s) = run(["SELECT GET_LOCK('a', 0)"])
        #expect(s[0].frozenSince == Date(timeIntervalSince1970: 1000))
    }
}
