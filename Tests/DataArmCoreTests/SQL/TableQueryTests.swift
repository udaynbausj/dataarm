import Foundation
import Testing
@testable import DataArmCore

@Suite struct TableQueryTests {
    @Test func plainBrowse() {
        let q = TableQuery(database: "shop", table: "orders")
        #expect(q.selectSQL() == "SELECT * FROM `shop`.`orders`\nLIMIT 1000")
        #expect(q.countSQL() == "SELECT COUNT(*) FROM `shop`.`orders`")
    }

    @Test func noLimit() {
        let q = TableQuery(database: "d", table: "t", limit: nil)
        #expect(q.selectSQL() == "SELECT * FROM `d`.`t`")
    }

    @Test func limitAndOffset() {
        var q = TableQuery(database: "d", table: "t", limit: 50, offset: 100)
        #expect(q.selectSQL().hasSuffix("LIMIT 50 OFFSET 100"))
        q.offset = 0
        #expect(q.selectSQL().hasSuffix("LIMIT 50"))
        q.limit = -5
        #expect(q.selectSQL().hasSuffix("LIMIT 0"))
    }

    @Test func sorting() {
        let q = TableQuery(database: "d", table: "t", sorts: [TableSort(column: "a"), TableSort(column: "we`ird", ascending: false)], limit: nil)
        #expect(q.selectSQL() == "SELECT * FROM `d`.`t`\nORDER BY `a` ASC, `we``ird` DESC")
    }

    struct Case: CustomTestStringConvertible {
        var filter: TableFilter
        var expected: String
        var testDescription: String { "\(filter.op.rawValue) \(filter.value)" }
    }

    static let cases: [Case] = [
        Case(filter: TableFilter(column: "id", op: .equal, value: "5", kind: .integer), expected: "`id` = 5"),
        Case(filter: TableFilter(column: "id", op: .equal, value: "5", kind: .text), expected: "`id` = '5'"),
        Case(filter: TableFilter(column: "id", op: .equal, value: "5 OR 1=1", kind: .integer), expected: "`id` = '5 OR 1=1'"),
        Case(filter: TableFilter(column: "name", op: .equal, value: "O'Brien"), expected: "`name` = 'O\\'Brien'"),
        Case(filter: TableFilter(column: "n", op: .notEqual, value: "3", kind: .integer), expected: "`n` != 3"),
        Case(filter: TableFilter(column: "n", op: .less, value: "3", kind: .decimal), expected: "`n` < 3"),
        Case(filter: TableFilter(column: "n", op: .lessOrEqual, value: "3.5", kind: .decimal), expected: "`n` <= 3.5"),
        Case(filter: TableFilter(column: "n", op: .greater, value: "-3", kind: .integer), expected: "`n` > -3"),
        Case(filter: TableFilter(column: "n", op: .greaterOrEqual, value: "x", kind: .integer), expected: "`n` >= 'x'"),
        Case(filter: TableFilter(column: "d", op: .greaterOrEqual, value: "2024-01-01", kind: .date), expected: "`d` >= '2024-01-01'"),
        Case(filter: TableFilter(column: "s", op: .like, value: "a%"), expected: "`s` LIKE 'a%'"),
        Case(filter: TableFilter(column: "s", op: .notLike, value: "a_c"), expected: "`s` NOT LIKE 'a_c'"),
        Case(filter: TableFilter(column: "s", op: .isNull), expected: "`s` IS NULL"),
        Case(filter: TableFilter(column: "s", op: .isNotNull, value: "ignored"), expected: "`s` IS NOT NULL"),
        Case(filter: TableFilter(column: "s", op: .contains, value: "abc"), expected: "`s` LIKE '%abc%'"),
        Case(filter: TableFilter(column: "s", op: .contains, value: "50%_off"), expected: "`s` LIKE '%50\\\\%\\\\_off%'"),
        Case(filter: TableFilter(column: "s", op: .contains, value: "it's"), expected: "`s` LIKE '%it\\'s%'"),
        Case(filter: TableFilter(column: "s", op: .startsWith, value: "ab"), expected: "`s` LIKE 'ab%'"),
        Case(filter: TableFilter(column: "s", op: .endsWith, value: "ab"), expected: "`s` LIKE '%ab'"),
        Case(filter: TableFilter(column: "id", op: .in, value: "1, 2,3", kind: .integer), expected: "`id` IN (1, 2, 3)"),
        Case(filter: TableFilter(column: "s", op: .in, value: "a, b"), expected: "`s` IN ('a', 'b')"),
        Case(filter: TableFilter(column: "s", op: .in, value: "'a,b', 'it''s', c"), expected: "`s` IN ('a,b', 'it\\'s', 'c')"),
        Case(filter: TableFilter(column: "a`b", op: .equal, value: "1", kind: .integer), expected: "`a``b` = 1"),
    ]

    @Test(arguments: cases)
    func condition(c: Case) {
        let q = TableQuery(database: "d", table: "t", filters: [c.filter], limit: nil)
        #expect(q.selectSQL() == "SELECT * FROM `d`.`t`\nWHERE " + c.expected)
        #expect(q.countSQL() == "SELECT COUNT(*) FROM `d`.`t`\nWHERE " + c.expected)
    }

    @Test func filtersJoinedByAnd() {
        let q = TableQuery(database: "d", table: "t", filters: [
            TableFilter(column: "a", op: .equal, value: "1", kind: .integer),
            TableFilter(column: "b", op: .isNull),
        ], limit: nil)
        #expect(q.selectSQL().contains("WHERE `a` = 1 AND `b` IS NULL"))
    }

    @Test func emptyInListAndBlankColumnAreDropped() {
        let q = TableQuery(database: "d", table: "t", filters: [
            TableFilter(column: "a", op: .in, value: " , "),
            TableFilter(column: "", op: .equal, value: "1"),
        ], limit: nil)
        #expect(!q.selectSQL().contains("WHERE"))
    }

    @Test func rawWhereReplacesFilters() {
        let q = TableQuery(database: "d", table: "t",
                           filters: [TableFilter(column: "a", op: .equal, value: "1")],
                           rawWhere: "  created_at > NOW() - INTERVAL 1 DAY ; ", sorts: [TableSort(column: "id")], limit: 10)
        #expect(q.selectSQL() == "SELECT * FROM `d`.`t`\nWHERE created_at > NOW() - INTERVAL 1 DAY\nORDER BY `id` ASC\nLIMIT 10")
        #expect(q.countSQL() == "SELECT COUNT(*) FROM `d`.`t`\nWHERE created_at > NOW() - INTERVAL 1 DAY")
    }

    @Test func blankRawWhereFallsBackToFilters() {
        let q = TableQuery(database: "d", table: "t",
                           filters: [TableFilter(column: "a", op: .isNull)], rawWhere: "  \n ", limit: nil)
        #expect(q.selectSQL().contains("WHERE `a` IS NULL"))
    }

    @Test func rawWhereWithTrailingCommentDoesNotSwallowLimit() {
        let q = TableQuery(database: "d", table: "t", rawWhere: "a = 1 -- only a", limit: 10)
        let sql = q.selectSQL()
        // Each clause is on its own line, so the comment ends at its line.
        let lines = sql.split(separator: "\n").map(String.init)
        #expect(lines.last == "LIMIT 10")
        #expect(StatementCheck.isReadOnly(sql))
    }

    @Test func browseQueryIsReadOnly() {
        let q = TableQuery(database: "d`; DROP TABLE x; --", table: "t'", filters: [
            TableFilter(column: "a", op: .equal, value: "1'; DELETE FROM t; --"),
            TableFilter(column: "b", op: .contains, value: "x\\"),
        ], sorts: [TableSort(column: "c`d")], limit: 10)
        #expect(StatementCheck.isReadOnly(q.selectSQL()))
        #expect(StatementCheck.isReadOnly(q.countSQL()))
        #expect(StatementSplitter.split(q.selectSQL()).count == 1)
    }

    @Test func splitList() {
        #expect(TableQuery.splitList("1,2") == ["1", "2"])
        #expect(TableQuery.splitList("") == [])
        #expect(TableQuery.splitList("'a'") == ["a"])
        #expect(TableQuery.splitList("''") == [""])
        #expect(TableQuery.splitList("a,,b") == ["a", "b"])
    }

    @Test func searchAlone() {
        let q = TableQuery(database: "d", table: "t", search: TableSearch(text: "50%_x", columns: ["a", "b`c"]), limit: nil)
        #expect(q.countSQL() == "SELECT COUNT(*) FROM `d`.`t`\nWHERE (`a` LIKE '%50\\\\%\\\\_x%' OR `b``c` LIKE '%50\\\\%\\\\_x%')")
    }

    @Test func searchWithFilters() {
        let q = TableQuery(database: "d", table: "t", filters: [TableFilter(column: "n", op: .greater, value: "1", kind: .integer)],
                           search: TableSearch(text: "ab", columns: ["a"]), limit: nil)
        #expect(q.whereClause == "`n` > 1 AND (`a` LIKE '%ab%')")
    }

    @Test func searchWithTypedWhereIsBracketed() {
        let q = TableQuery(database: "d", table: "t", rawWhere: "a = 1 OR b = 2 -- note",
                           search: TableSearch(text: "x", columns: ["c"]), limit: nil)
        #expect(q.whereClause == "(\na = 1 OR b = 2 -- note\n) AND (`c` LIKE '%x%')")
    }

    @Test func emptySearchAddsNothing() {
        let q = TableQuery(database: "d", table: "t", search: TableSearch(text: "", columns: ["a"]), limit: nil)
        #expect(q.whereClause == nil)
        let none = TableQuery(database: "d", table: "t", search: TableSearch(text: "x", columns: []), limit: nil)
        #expect(none.whereClause == nil)
    }
}
