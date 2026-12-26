import Foundation
import Testing
@testable import DataArmCore

struct WidgetQueryTests {
    private let inputs = [
        BoardInput(name: "country", defaultValue: "IN"),
        BoardInput(name: "n", defaultValue: "10"),
        BoardInput(name: "status", kind: .choice(["PAID", "PENDING"]), defaultValue: "PAID"),
    ]

    private func build(_ sql: String, _ values: [String: String] = [:]) throws -> String {
        try WidgetQuery.build(sql: sql, inputs: inputs, values: values)
    }

    @Test func replacesPlaceholderWithQuotedValue() throws {
        #expect(try build("SELECT * FROM t WHERE country = $country", ["country": "US"])
            == "SELECT * FROM t WHERE country = 'US'")
    }

    @Test func usesTheDefaultWhenNoValueIsGiven() throws {
        #expect(try build("SELECT * FROM t WHERE country = $country") == "SELECT * FROM t WHERE country = 'IN'")
    }

    @Test func quotedPlaceholderIsReplacedWhole() throws {
        #expect(try build("SELECT * FROM t WHERE country = '$country'", ["country": "US"])
            == "SELECT * FROM t WHERE country = 'US'")
        #expect(try build("SELECT * FROM t WHERE country = \"$country\"", ["country": "US"])
            == "SELECT * FROM t WHERE country = 'US'")
    }

    @Test func numbersStayBareSoLimitWorks() throws {
        #expect(try build("SELECT 1 LIMIT $n", ["n": "25"]) == "SELECT 1 LIMIT 25")
        #expect(try build("SELECT * FROM t WHERE code = $country", ["country": "007"]) == "SELECT * FROM t WHERE code = '007'")
        #expect(try build("SELECT * FROM t WHERE x = $country", ["country": "1e5"]) == "SELECT * FROM t WHERE x = '1e5'")
    }

    @Test func injectionIsQuotedNotExecuted() throws {
        let evil = "x'; DROP TABLE t; --"
        let sql = try build("SELECT * FROM t WHERE country = $country", ["country": evil])
        #expect(sql == "SELECT * FROM t WHERE country = 'x\\'; DROP TABLE t; --'")
        // Still one statement, still read-only.
        #expect(StatementSplitter.split(sql).count == 1)
        #expect(StatementCheck.isReadOnly(sql))
        let quoted = try build("SELECT * FROM t WHERE country = '$country'", ["country": evil])
        #expect(quoted == sql)
        let backslash = try build("SELECT * FROM t WHERE country = $country", ["country": "a\\"])
        #expect(backslash == "SELECT * FROM t WHERE country = 'a\\\\'")
    }

    @Test func dollarInsideStringsCommentsAndBackticksIsLeftAlone() throws {
        let sql = "SELECT '$country and $nope' AS a, `$weird` /* $comment */ FROM t -- $tail\n WHERE x = $n"
        #expect(try build(sql, ["n": "3"])
            == "SELECT '$country and $nope' AS a, `$weird` /* $comment */ FROM t -- $tail\n WHERE x = 3")
        #expect(WidgetQuery.placeholders(in: sql) == ["n"])
    }

    @Test func unknownPlaceholderIsAnErrorThatNamesIt() {
        do {
            _ = try build("SELECT $missing")
            Issue.record("expected an error")
        } catch let e as DataArmError {
            guard case .invalid(let m) = e else { Issue.record("wrong error \(e)"); return }
            #expect(m.contains("$missing"))
        } catch { Issue.record("wrong error \(error)") }
    }

    @Test func choiceRefusesAValueOutsideTheOptions() {
        #expect(throws: DataArmError.self) { try build("SELECT $status", ["status": "x' OR '1'='1"]) }
        #expect((try? build("SELECT $status", ["status": "PENDING"])) == "SELECT 'PENDING'")
    }

    @Test func refusesStatementsThatChangeData() {
        for sql in ["DELETE FROM t", "UPDATE t SET a = 1", "INSERT INTO t VALUES (1)", "DROP TABLE t",
                    "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT 1 FOR UPDATE"] {
            do {
                _ = try build(sql)
                Issue.record("accepted \(sql)")
            } catch let e as DataArmError {
                #expect(e == .invalid("Widgets can only run statements that read data."), "\(sql)")
            } catch { Issue.record("wrong error \(error)") }
        }
    }

    @Test func refusesMoreThanOneStatement() {
        #expect(throws: DataArmError.self) { try build("SELECT 1; SELECT 2") }
        #expect(throws: DataArmError.self) { try build("SELECT 1; DROP TABLE t") }
        #expect(throws: DataArmError.self) { try build("   ") }
    }

    @Test func aTrailingSemicolonIsFine() throws {
        #expect(try build("SELECT 1;") == "SELECT 1")
    }

    @Test func timeLimitHintOnlyOnPlainSelect() throws {
        let t = Duration.seconds(5)
        #expect(try WidgetQuery.build(sql: "SELECT 1", inputs: [], values: [:], timeLimit: t)
            == "SELECT /*+ MAX_EXECUTION_TIME(5000) */ 1")
        #expect(try WidgetQuery.build(sql: "SHOW GLOBAL STATUS", inputs: [], values: [:], timeLimit: t) == "SHOW GLOBAL STATUS")
        #expect(try WidgetQuery.build(sql: "WITH a AS (SELECT 1) SELECT * FROM a", inputs: [], values: [:], timeLimit: t)
            == "WITH a AS (SELECT 1) SELECT * FROM a")
        #expect(try WidgetQuery.build(sql: "SELECT /*+ NO_ICP(t) */ 1", inputs: [], values: [:], timeLimit: t)
            == "SELECT /*+ NO_ICP(t) */ 1")
        #expect(try WidgetQuery.build(sql: "SELECT 1", inputs: [], values: [:], timeLimit: .milliseconds(1500))
            == "SELECT /*+ MAX_EXECUTION_TIME(1500) */ 1")
    }
}
