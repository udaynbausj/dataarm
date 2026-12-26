import AppKit
import DataArmCore

/// Part of `--selftest-query`: in-memory filter, search, sort and top values of a loaded result, first on
/// hand-made rows (exact answers), then through a real query tab and its grid.
@MainActor
enum ResultFilteringSelfTest {
    typealias Check = (String, Bool, String) -> Void

    static func pure(_ check: Check) {
        let kinds: [ColumnKind] = [.integer, .text, .decimal, .datetime]
        let rows: [Row] = [
            [.text("10"), .text("Apple"), .text("2.50"), .text("2026-01-05 10:00:00")],
            [.text("9"), .text("banana"), .null, .text("2026-03-01 00:00:00")],
            [.text("100"), .null, .text("10"), .null],
            [.null, .text("Cherry pie"), .text("-1"), .text("2025-12-31 23:59:59")],
            [.text("9"), .text("apple"), .text("2.5"), .text("2026-01-05 10:00:00")],
        ]
        func ids(_ spec: ResultFiltering.Spec) -> [Int] {
            ResultFiltering.order(rows: rows, kinds: kinds, spec: spec) ?? Array(rows.indices)
        }
        func filter(_ column: Int, _ f: GridColumnFilter) -> ResultFiltering.Spec {
            ResultFiltering.Spec(filters: [column: f], searchColumns: [0, 1, 2, 3])
        }

        check("client filter: numbers compare as numbers", ids(filter(0, .init(op: .greater, value: "9"))) == [0, 2],
              "\(ids(filter(0, .init(op: .greater, value: "9"))))")
        check("client filter: 2.5 equals 2.50 in a decimal column", ids(filter(2, .init(op: .equal, value: "2.5"))) == [0, 4], "")
        check("client filter: text equals ignores case", ids(filter(1, .init(op: .equal, value: "APPLE"))) == [0, 4], "")
        check("client filter: contains ignores case", ids(filter(1, .init(op: .contains, value: "PIE"))) == [3], "")
        check("client filter: starts with", ids(filter(1, .init(op: .startsWith, value: "ban"))) == [1], "")
        check("client filter: LIKE with _ and %", ids(filter(1, .init(op: .like, value: "_pple%"))) == [0, 4], "")
        check("client filter: NULL never matches a comparison", ids(filter(1, .init(op: .notEqual, value: "apple"))) == [1, 3],
              "\(ids(filter(1, .init(op: .notEqual, value: "apple"))))")
        check("client filter: is NULL", ids(filter(2, .init(op: .isNull))) == [1], "")
        check("client filter: is not NULL", ids(filter(0, .init(op: .isNotNull))) == [0, 1, 2, 4], "")
        check("client filter: between is inclusive", ids(filter(2, .init(op: .between, value: "-1", secondValue: "2.5"))) == [0, 3, 4], "")
        check("client filter: dates compare in time order",
              ids(filter(3, .init(op: .less, value: "2026-01-05 10:00:00"))) == [3], "")
        check("client filter: one of", ids(filter(0, .init(op: .oneOf, values: ["9", "100"]))) == [1, 2, 4], "")
        var both = filter(0, .init(op: .equal, value: "9"))
        both.filters[1] = .init(op: .contains, value: "an")
        check("client filter: filters are ANDed", ids(both) == [1], "")
        var search = ResultFiltering.Spec(search: "APP", searchColumns: [1])
        check("client search: any shown column, case-insensitive", ids(search) == [0, 4], "")
        search.searchColumns = [0]
        check("client search: hidden columns are not searched", ids(search) == [], "")

        var sort = ResultFiltering.Spec()
        sort.sortColumn = 0
        check("client sort: numeric with NULL last", ids(sort) == [1, 4, 0, 2, 3], "\(ids(sort))")
        sort.sortAscending = false
        check("client sort: descending keeps NULL last", ids(sort) == [2, 0, 1, 4, 3], "\(ids(sort))")
        sort.filters = [1: .init(op: .contains, value: "a")]
        check("client sort after filter", ids(sort) == [0, 1, 4], "\(ids(sort))")
        check("clearing everything restores the server's order",
              ResultFiltering.order(rows: rows, kinds: kinds, spec: .init()) == nil, "")

        let top = ResultFiltering.topValues(rows: rows, kinds: kinds, spec: .init(), column: 0)
        check("top values: most frequent first, NULL counted", top.first == GridTopValue(value: .text("9"), count: 2)
              && top.contains(GridTopValue(value: .null, count: 1)), "\(top)")
        let topFiltered = ResultFiltering.topValues(rows: rows, kinds: kinds,
                                                    spec: .init(filters: [1: .init(op: .contains, value: "apple"), 0: .init(op: .equal, value: "10")]),
                                                    column: 0)
        check("top values ignore their own column's filter but keep the others",
              topFiltered.map(\.value) == [.text("10"), .text("9")], "\(topFiltered)")
    }

    /// Through the tab: a filter from the column popover path, the count note, search, then clearing.
    static func throughTab(_ tab: QueryTab, _ check: Check) async {
        guard let src = tab.gridSource, let idColumn = src.result.columns.firstIndex(where: { $0.name == "id" }) else {
            check("client filter through the tab", false, "no result with an id column")
            return
        }
        let total = src.result.rows.count
        tab.grid(tab.grid, applyFilter: GridColumnFilter(op: .lessOrEqual, value: "100"), forColumn: idColumn)
        await tab.pendingSort?.value
        let shown = tab.grid.rowCount
        var allSmall = true
        for row in 0..<min(shown, 200) {
            if case .text(let t) = src.gridCell(row: row, column: idColumn), let n = Int(t), n <= 100 { continue }
            allSmall = false
        }
        check("client filter through the tab keeps only matching rows", shown > 0 && shown < total && allSmall, "\(shown) of \(total)")
        check("filtered result shows a chip and a count", !tab.filterStrip.isHidden && tab.filterStrip.chips.count == 1, "")
        check("header shows the column as filtered", tab.grid.displayColumns.first { $0.dataIndex == idColumn }?.gridHeaderCell.isFiltered == true, "")

        let started = ContinuousClock.now
        let top = await tab.grid(tab.grid, topValuesFor: idColumn)
        let ms = Double((ContinuousClock.now - started) / .milliseconds(1))
        check("top values from the loaded rows", (top?.count ?? 0) > 0 && (top?.count ?? 0) <= 12, "\(top?.count ?? -1) in \(Int(ms)) ms")

        tab.grid(tab.grid, clearFilterForColumn: idColumn)
        await tab.pendingSort?.value
        check("clearing the filter shows every row again", tab.grid.rowCount == total, "\(tab.grid.rowCount)")
    }
}
