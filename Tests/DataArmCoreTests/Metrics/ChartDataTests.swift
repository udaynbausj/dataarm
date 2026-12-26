import Foundation
import Testing
@testable import DataArmCore

struct ChartDataTests {
    private func col(_ name: String, _ kind: ColumnKind) -> ResultColumn {
        ResultColumn(name: name, typeName: kind.rawValue.uppercased(), kind: kind)
    }
    private func t(_ s: String) -> CellValue { .text(s) }

    @Test func barWithCategoryAndTwoSeries() throws {
        let cols = [col("status", .text), col("a", .integer), col("b", .decimal)]
        let rows: [Row] = [[t("PAID"), t("3"), t("1.5")], [t("NEW"), t("4"), .null]]
        let d = try ChartData.make(kind: .bar, columns: cols, rows: rows, mapping: WidgetMapping(x: "status", y: ["a", "b"]))
        #expect(d.xKind == .category)
        #expect(d.series.map(\.name) == ["a", "b"])
        #expect(d.series[0].points.map(\.y) == [3, 4])
        #expect(d.series[1].points.count == 1)   // NULL skipped
        #expect(d.series[1].points[0] == ChartPoint(x: .category("PAID"), y: 1.5))
    }

    @Test func textCellsThatLookLikeNumbersAreParsed() throws {
        let cols = [col("k", .text), col("v", .text)]
        let rows: [Row] = [[t("a"), t(" 12 ")], [t("b"), t("1,234.5")], [t("c"), t("n/a")]]
        let d = try ChartData.make(kind: .bar, columns: cols, rows: rows, mapping: WidgetMapping(x: "k", y: ["v"]))
        #expect(d.series[0].points.map(\.y) == [12, 1234.5])
        #expect(d.skippedCells == 1)
    }

    @Test func lineWithDatesUsesDateAxis() throws {
        let cols = [col("day", .date), col("n", .integer)]
        let rows: [Row] = [[t("2025-03-01"), t("5")], [t("2025-03-02"), t("7")], [.null, t("9")], [t("garbage"), t("1")]]
        let d = try ChartData.make(kind: .line, columns: cols, rows: rows, mapping: WidgetMapping(x: "day", y: ["n"]))
        #expect(d.xKind == .date)
        #expect(d.series[0].points.count == 2)
        guard case .date(let first) = d.series[0].points[0].x, case .date(let second) = d.series[0].points[1].x else {
            Issue.record("expected dates"); return
        }
        #expect(second.timeIntervalSince(first) == 86_400)
        #expect(d.skippedCells == 1)
    }

    @Test func datetimeWithFractionAndT() {
        let a = ChartData.parseDate("2025-03-01 10:30:15")
        let b = ChartData.parseDate("2025-03-01T10:30:15.5")
        #expect(a != nil && b != nil)
        #expect(b!.timeIntervalSince(a!) == 0.5)
        #expect(ChartData.parseDate("2025-13-01") == nil)
        #expect(ChartData.parseDate("hello") == nil)
    }

    @Test func lineWithNumberAxisAndBarWithNumbersAsCategories() throws {
        let cols = [col("n", .integer), col("v", .integer)]
        let rows: [Row] = [[t("1"), t("2")], [t("2"), t("4")]]
        let line = try ChartData.make(kind: .line, columns: cols, rows: rows, mapping: WidgetMapping(x: "n", y: ["v"]))
        #expect(line.xKind == .number)
        let bar = try ChartData.make(kind: .bar, columns: cols, rows: rows, mapping: WidgetMapping(x: "n", y: ["v"]))
        #expect(bar.xKind == .category)
    }

    @Test func pieKeepsSlicesAndFractions() throws {
        let cols = [col("s", .text), col("n", .integer)]
        let rows: [Row] = [[t("a"), t("1")], [t("b"), t("3")], [t("zero"), t("0")], [t("nul"), .null]]
        let d = try ChartData.make(kind: .pie, columns: cols, rows: rows, mapping: WidgetMapping(label: "s", value: "n"))
        #expect(d.slices.map(\.label) == ["b", "a"])
        #expect(d.slices.map(\.fraction) == [0.75, 0.25])
    }

    @Test func pieFoldsSmallSlicesIntoOther() throws {
        let cols = [col("s", .text), col("n", .integer)]
        let rows: [Row] = (1...12).map { [t("s\($0)"), t("\($0)")] }
        let d = try ChartData.make(kind: .pie, columns: cols, rows: rows, mapping: WidgetMapping(label: "s", value: "n"))
        #expect(d.slices.count == ChartData.maxPieSlices)
        #expect(d.slices.last?.label == "Other" && d.slices.last?.isOther == true)
        #expect(d.slices.first?.label == "s12")
        // 1+2+3+4+5 are folded.
        #expect(d.slices.last?.value == 15)
        #expect(abs(d.slices.reduce(0) { $0 + $1.fraction } - 1) < 1e-9)
    }

    @Test func pieWithExactlyEightSlicesIsNotFolded() throws {
        let cols = [col("s", .text), col("n", .integer)]
        let rows: [Row] = (1...8).map { [t("s\($0)"), t("\($0)")] }
        let d = try ChartData.make(kind: .pie, columns: cols, rows: rows, mapping: WidgetMapping(label: "s", value: "n"))
        #expect(d.slices.count == 8 && !d.slices.contains { $0.isOther })
    }

    @Test func missingColumnsAreErrors() {
        let cols = [col("a", .text)]
        #expect(throws: DataArmError.self) { try ChartData.make(kind: .bar, columns: cols, rows: [], mapping: WidgetMapping(x: "zzz", y: ["a"])) }
        #expect(throws: DataArmError.self) { try ChartData.make(kind: .bar, columns: cols, rows: [], mapping: WidgetMapping(x: "a", y: [])) }
        #expect(throws: DataArmError.self) { try ChartData.make(kind: .pie, columns: cols, rows: [], mapping: WidgetMapping()) }
    }

    @Test func emptyResultGivesEmptyChart() throws {
        let cols = [col("a", .text), col("b", .integer)]
        let d = try ChartData.make(kind: .bar, columns: cols, rows: [], mapping: WidgetMapping(x: "a", y: ["b"]))
        #expect(d.isEmpty)
    }

    @Test func autoPickChoosesAxisAndValues() {
        let cols = [col("id", .integer), col("name", .text), col("total", .decimal), col("n", .integer)]
        let bar = WidgetMapping.autoPick(kind: .bar, columns: cols)
        #expect(bar.x == "name" && bar.y == ["id", "total", "n"])
        let pie = WidgetMapping.autoPick(kind: .pie, columns: cols)
        #expect(pie.label == "name" && pie.value == "id")
        let score = WidgetMapping.autoPick(kind: .scoreboard, columns: [col("label", .text), col("count", .integer)])
        #expect(score.score == "count" && score.detail == "label")
        let dated = WidgetMapping.autoPick(kind: .line, columns: [col("day", .date), col("n", .integer)])
        #expect(dated.x == "day" && dated.y == ["n"])
    }
}
