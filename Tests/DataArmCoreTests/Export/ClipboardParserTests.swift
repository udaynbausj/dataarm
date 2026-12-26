import Foundation
import Testing
@testable import DataArmCore

@Suite struct ClipboardParserTests {
    @Test func singleValue() {
        #expect(ClipboardParser.parse("hello, world\n") == .init(format: .single, rows: [["hello, world"]]))
    }

    @Test func tsvBlock() {
        let t = ClipboardParser.parse("1\ta\n2\tb\n")
        #expect(t.format == .tsv && t.header == nil && t.rows == [["1", "a"], ["2", "b"]])
    }

    @Test func tsvWithHeaderMatchingColumnNames() {
        let t = ClipboardParser.parse("ID\tName\n1\ta", columnNames: ["id", "name", "other"])
        #expect(t.header == ["ID", "Name"] && t.rows == [["1", "a"]])
    }

    @Test func csvQuotedFieldsAndEmbeddedNewlines() {
        let t = ClipboardParser.parse("a,b\n\"x, y\",\"line1\nline2\"\n\"say \"\"hi\"\"\",3")
        #expect(t.format == .csv)
        #expect(t.rows == [["a", "b"], ["x, y", "line1\nline2"], ["say \"hi\"", "3"]])
    }

    @Test func markdownTableWithEscapes() {
        let text = """
        | id | time\\_period | note |
        | :--- | :--- | :--- |
        | 7 | 202601 | a\\|b<br>c |
        | 8 | 202602 | null |
        """
        let t = ClipboardParser.parse(text)
        #expect(t.format == .markdown)
        #expect(t.header == ["id", "time_period", "note"])
        #expect(t.rows == [["7", "202601", "a|b\nc"], ["8", "202602", "null"]])
    }

    @Test func markdownRoundTripsWithTheWriter() {
        let columns = [ResultColumn(name: "a_b", typeName: "VARCHAR", kind: .text), ResultColumn(name: "c", typeName: "INT", kind: .integer)]
        let copied = ClipboardFormat.markdown.render(columns: columns, rows: [[.text("x*y|z`"), .null]])
        let t = ClipboardParser.parse(copied)
        #expect(t.header == ["a_b", "c"] && t.rows == [["x*y|z`", "null"]])
    }

    @Test func jsonArrayOfObjectsKeepsKeyOrder() {
        let t = ClipboardParser.parse(#"[{"zeta": 1, "alpha": "x", "n": null, "ok": true}, {"zeta": 2, "alpha": "y"}]"#)
        #expect(t.format == .json && t.header == ["zeta", "alpha", "n", "ok"])
        #expect(t.rows == [["1", "x", "null", "1"], ["2", "y", "null", "null"]])
    }

    @Test func nullLiterals() {
        #expect(["null", "NULL", "<null>", "\\N"].allSatisfy(ClipboardParser.isNullLiteral))
        #expect(!ClipboardParser.isNullLiteral("") && !ClipboardParser.isNullLiteral("Null value"))
    }

    @Test func linesWithoutDelimitersGoDownOneColumn() {
        let t = ClipboardParser.parse("a\nb\nc")
        #expect(t.format == .single && t.rows == [["a"], ["b"], ["c"]])
    }
}
