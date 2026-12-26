import Foundation
import Testing
@testable import DataArmCore

func col(_ name: String, _ kind: ColumnKind) -> ResultColumn {
    ResultColumn(name: name, typeName: kind.rawValue.uppercased(), kind: kind)
}

func render(_ make: (ExportSink) -> ExportWriter, columns: [ResultColumn], batches: [[Row]]) throws -> String {
    let sink = MemorySink()
    let w = make(sink)
    try w.begin(columns: columns)
    for b in batches { try w.write(rows: b) }
    try w.finish()
    return sink.string
}

@Suite struct CSVTests {
    let cols = [col("id", .integer), col("name", .text)]

    func csv(_ rows: [Row], _ o: DelimitedOptions = .csv, columns: [ResultColumn]? = nil) throws -> String {
        try render({ DelimitedWriter(sink: $0, options: o) }, columns: columns ?? cols, batches: [rows])
    }

    @Test func basic() throws {
        #expect(try csv([[.text("1"), .text("ann")], [.text("2"), .text("bob")]]) == "id,name\n1,ann\n2,bob\n")
    }

    @Test(arguments: [
        ("plain", "plain"),
        ("has,comma", "\"has,comma\""),
        ("has\"quote", "\"has\"\"quote\""),
        ("\"", "\"\"\"\""),
        ("two\nlines", "\"two\nlines\""),
        ("cr\rhere", "\"cr\rhere\""),
        ("crlf\r\nhere", "\"crlf\r\nhere\""),
        (" spaces ", " spaces "),
        ("tab\there", "tab\there"),
        ("", ""),
        ("日本語,😀", "\"日本語,😀\""),
        ("semi;colon", "semi;colon"),
    ])
    func quoting(_ value: String, _ field: String) throws {
        #expect(try csv([[.text("1"), .text(value)]]) == "id,name\n1,\(field)\n")
    }

    @Test func headerIsQuotedToo() throws {
        let c = [col("a,b", .text), col("say \"hi\"", .text)]
        #expect(try csv([], columns: c) == "\"a,b\",\"say \"\"hi\"\"\"\n")
    }

    @Test func noHeader() throws {
        var o = DelimitedOptions.csv
        o.includeHeader = false
        #expect(try csv([[.text("1"), .text("a")]], o) == "1,a\n")
    }

    @Test func nullText() throws {
        #expect(try csv([[.null, .text("")]]) == "id,name\n,\n")
        var o = DelimitedOptions.csv
        o.nullText = "NULL"
        #expect(try csv([[.null, .text("")]], o) == "id,name\nNULL,\n")
        o.nullText = "\\N"
        #expect(try csv([[.null, .null]], o) == "id,name\n\\N,\\N\n")
    }

    @Test func crlfAndBOM() throws {
        var o = DelimitedOptions.csv
        o.lineEnding = .crlf
        o.byteOrderMark = true
        let sink = MemorySink()
        let w = DelimitedWriter(sink: sink, options: o)
        try w.begin(columns: cols)
        try w.write(rows: [[.text("1"), .text("é")]])
        try w.finish()
        #expect(Array(sink.bytes.prefix(3)) == [0xEF, 0xBB, 0xBF])
        #expect(String(decoding: sink.bytes.dropFirst(3), as: UTF8.self) == "id,name\r\n1,é\r\n")
    }

    @Test func binaryIsHex() throws {
        let c = [col("b", .binary)]
        #expect(try csv([[.bytes(Data([0xCA, 0xFE]))], [.bytes(Data())]], columns: c) == "b\n0xCAFE\n\n")
    }

    @Test func tsv() throws {
        let out = try csv([[.text("1"), .text("a\tb")], [.text("2"), .text("plain, comma")]], .tsv)
        #expect(out == "id\tname\n1\t\"a\tb\"\n2\tplain, comma\n")
    }

    @Test func customDelimiters() throws {
        var o = DelimitedOptions.csv
        o.delimiter = ";"
        #expect(try csv([[.text("1"), .text("a;b")]], o) == "id;name\n1;\"a;b\"\n")
        o.delimiter = "||"
        #expect(try csv([[.text("1"), .text("a|b")], [.text("2"), .text("a||b")]], o) == "id||name\n1||a|b\n2||\"a||b\"\n")
    }

    @Test func manyBatchesAreOneFile() throws {
        let batch: [Row] = (0..<1000).map { [.text("\($0)"), .text("row")] }
        let out = try render({ DelimitedWriter(sink: $0) }, columns: cols, batches: Array(repeating: batch, count: 5))
        #expect(out.split(separator: "\n").count == 5001)
    }

    @Test func sinkReceivesBigChunksAndMemoryStaysFlat() throws {
        final class Counting: ExportSink {
            var writes = 0, bytes = 0, biggest = 0, closed = false
            func write(_ b: [UInt8]) throws { writes += 1; bytes += b.count; biggest = max(biggest, b.count) }
            func close() throws { closed = true }
        }
        let sink = Counting()
        let w = DelimitedWriter(sink: sink)
        try w.begin(columns: cols)
        let batch: [Row] = (0..<1000).map { [.text("\($0)"), .text(String(repeating: "x", count: 50))] }
        for _ in 0..<200 { try w.write(rows: batch) }   // ~11 MB
        try w.finish()
        #expect(sink.closed)
        #expect(sink.bytes > 10_000_000)
        #expect(sink.biggest < 200_000)     // never accumulates more than a chunk
        #expect(sink.writes > 100)
    }

    @Test func writesToFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-export-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = DelimitedWriter(sink: try FileSink(url: url))
        try w.begin(columns: cols)
        try w.write(rows: [[.text("1"), .text("é")]])
        try w.finish()
        #expect(try String(contentsOf: url, encoding: .utf8) == "id,name\n1,é\n")
    }

    @Test func fileSinkReportsBadPath() {
        #expect(throws: DataArmError.self) { _ = try FileSink(url: URL(fileURLWithPath: "/nonexistent-dir-xyz/out.csv")) }
    }
}

@Suite struct JSONExportTests {
    func json(_ columns: [ResultColumn], _ rows: [Row], _ o: JSONExportOptions = JSONExportOptions()) throws -> String {
        try render({ JSONWriter(sink: $0, options: o) }, columns: columns, batches: [rows])
    }

    @Test func arrayOfObjects() throws {
        let out = try json([col("id", .integer), col("name", .text)], [[.text("1"), .text("ann")], [.text("2"), .null]])
        #expect(out == "[\n  {\"id\":1,\"name\":\"ann\"},\n  {\"id\":2,\"name\":null}\n]\n")
        // And it parses.
        let parsed = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Any]]
        #expect(parsed?.count == 2)
        #expect(parsed?[0]["name"] as? String == "ann")
        #expect(parsed?[1]["name"] is NSNull)
    }

    @Test func emptyResult() throws {
        #expect(try json([col("id", .integer)], []) == "[]\n")
        #expect(try json([col("id", .integer)], [], JSONExportOptions(lines: true)) == "")
    }

    @Test func jsonLines() throws {
        let out = try json([col("a", .integer)], [[.text("1")], [.text("2")]], JSONExportOptions(lines: true))
        #expect(out == "{\"a\":1}\n{\"a\":2}\n")
    }

    @Test(arguments: [
        ("12", true), ("-12", true), ("0", true), ("1.5", true), ("-0.5", true), ("1e10", true), ("1.5E-3", true),
        ("12345678901234567890", true), ("123456789.123456789", true),
        ("01", false), (".5", false), ("5.", false), ("+1", false), ("NaN", false), ("1e", false), ("", false), ("0x10", false), ("--1", false), ("1 2", false),
    ])
    func numbersAreBareOnlyWhenValidJSON(_ text: String, _ bare: Bool) throws {
        let out = try json([col("n", .decimal)], [[.text(text)]], JSONExportOptions(lines: true))
        let expected = bare ? "{\"n\":\(text)}\n" : "{\"n\":\(JSONWriter.quote(text))}\n"
        #expect(out == expected)
    }

    @Test func textLookingLikeNumberStaysString() throws {
        #expect(try json([col("s", .text)], [[.text("42")]], JSONExportOptions(lines: true)) == "{\"s\":\"42\"}\n")
    }

    @Test func bigNumbersOption() throws {
        let rows: [Row] = [[.text("12345678901234567890")], [.text("123456789012345")], [.text("0.1234567890123456789")], [.text("-9007199254740993")]]
        let kept = try json([col("n", .decimal)], rows, JSONExportOptions(lines: true))
        #expect(kept == "{\"n\":12345678901234567890}\n{\"n\":123456789012345}\n{\"n\":0.1234567890123456789}\n{\"n\":-9007199254740993}\n")
        let strings = try json([col("n", .decimal)], rows, JSONExportOptions(lines: true, bigNumbersAsStrings: true))
        #expect(strings == "{\"n\":\"12345678901234567890\"}\n{\"n\":123456789012345}\n{\"n\":\"0.1234567890123456789\"}\n{\"n\":\"-9007199254740993\"}\n")
        // Floats are doubles anyway; leave them.
        let f = try json([col("n", .float)], [[.text("1.2345678901234567e30")]], JSONExportOptions(lines: true, bigNumbersAsStrings: true))
        #expect(f == "{\"n\":1.2345678901234567e30}\n")
    }

    @Test func jsonColumnsAreEmbedded() throws {
        let c = [col("doc", .json)]
        let out = try json(c, [[.text("{\"a\": [1, 2, {\"b\": \"x y\"}]}")], [.text("[1,\n 2]")], [.text("\"str\"")], [.text("5")], [.text("not json")], [.text("")], [.text("{\"a\":")]], JSONExportOptions(lines: true))
        let lines = out.split(separator: "\n").map(String.init)
        #expect(lines[0] == "{\"doc\":{\"a\":[1,2,{\"b\":\"x y\"}]}}")
        #expect(lines[1] == "{\"doc\":[1,2]}")
        #expect(lines[2] == "{\"doc\":\"str\"}")
        #expect(lines[3] == "{\"doc\":5}")
        #expect(lines[4] == "{\"doc\":\"not json\"}")
        #expect(lines[5] == "{\"doc\":\"\"}")
        #expect(lines[6] == "{\"doc\":\"{\\\"a\\\":\"}")
        #expect(lines.count == 7)
    }

    @Test func binaryIsBase64() throws {
        let out = try json([col("b", .binary)], [[.bytes(Data([0xDE, 0xAD, 0xBE, 0xEF]))]], JSONExportOptions(lines: true))
        #expect(out == "{\"b\":\"3q2+7w==\"}\n")
    }

    @Test func stringEscaping() throws {
        let out = try json([col("s", .text)], [[.text("q\" b\\ n\n r\r t\t \u{08}\u{0C} \u{01} é 😀 /")]], JSONExportOptions(lines: true))
        #expect(out == "{\"s\":\"q\\\" b\\\\ n\\n r\\r t\\t \\b\\f \\u0001 é 😀 /\"}\n")
        let parsed = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]
        #expect(parsed?["s"] as? String == "q\" b\\ n\n r\r t\t \u{08}\u{0C} \u{01} é 😀 /")
    }

    @Test func keysAreEscaped() throws {
        let out = try json([col("a\"b", .text)], [[.text("x")]], JSONExportOptions(lines: true))
        #expect(out == "{\"a\\\"b\":\"x\"}\n")
    }

    @Test func batchesJoinCleanly() throws {
        let out = try render({ JSONWriter(sink: $0) }, columns: [col("a", .integer)], batches: [[[.text("1")]], [], [[.text("2")], [.text("3")]]])
        let parsed = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Int]]
        #expect(parsed?.compactMap { $0["a"] } == [1, 2, 3])
    }
}

@Suite struct SQLExportTests {
    let cols = [col("id", .integer), col("name", .text), col("data", .binary)]

    func sql(_ rows: [Row], _ o: SQLExportOptions) throws -> String {
        try render({ SQLInsertWriter(sink: $0, options: o) }, columns: cols, batches: [rows])
    }

    @Test func singleStatement() throws {
        let out = try sql([[.text("1"), .text("it's"), .bytes(Data([1, 2]))], [.text("2"), .null, .null]], SQLExportOptions(database: "shop", table: "t"))
        #expect(out == "INSERT INTO `shop`.`t` (`id`,`name`,`data`) VALUES\n(1,'it\\'s',0x0102),\n(2,NULL,NULL);\n")
    }

    @Test func tableWithoutDatabase() throws {
        let out = try sql([[.text("1"), .text("a"), .null]], SQLExportOptions(table: "t"))
        #expect(out.hasPrefix("INSERT INTO `t` (`id`,`name`,`data`) VALUES\n"))
    }

    @Test func rowsPerStatement() throws {
        let rows: [Row] = (1...5).map { [.text("\($0)"), .text("n"), .null] }
        let out = try sql(rows, SQLExportOptions(table: "t", rowsPerStatement: 2))
        #expect(out.components(separatedBy: "INSERT INTO").count - 1 == 3)
        #expect(out.components(separatedBy: ";\n").count - 1 == 3)
        #expect(StatementSplitter.split(out).count == 3)
    }

    @Test func rowsPerStatementAcrossBatches() throws {
        let one: [Row] = [[.text("1"), .text("a"), .null]]
        let out = try render({ SQLInsertWriter(sink: $0, options: SQLExportOptions(table: "t", rowsPerStatement: 3)) },
                             columns: cols, batches: [one, one, one, one])
        #expect(StatementSplitter.split(out).count == 2)
    }

    @Test func defaultIs500() throws {
        let rows: [Row] = (1...1001).map { [.text("\($0)"), .text("n"), .null] }
        let out = try sql(rows, SQLExportOptions(table: "t"))
        #expect(StatementSplitter.split(out).count == 3)
    }

    @Test func createTablePrepended() throws {
        let create = "CREATE TABLE `t` (\n  `id` int NOT NULL\n) ENGINE=InnoDB"
        let out = try sql([[.text("1"), .text("a"), .null]], SQLExportOptions(table: "t", createTableSQL: create))
        #expect(out.hasPrefix(create + ";\n\nINSERT INTO"))
        let withSemi = try sql([], SQLExportOptions(table: "t", createTableSQL: create + ";"))
        #expect(withSemi == create + ";\n\n")
    }

    @Test func noRowsNoInsert() throws {
        #expect(try sql([], SQLExportOptions(table: "t")) == "")
    }

    @Test func numbersAreBareOnlyWhenNumeric() throws {
        let out = try sql([[.text("1; DROP TABLE t"), .text("5"), .null]], SQLExportOptions(table: "t"))
        #expect(out.contains("('1; DROP TABLE t','5',NULL)"))
        #expect(StatementSplitter.split(out).count == 1)
    }

    @Test func columnNamesAreQuoted() throws {
        let out = try render({ SQLInsertWriter(sink: $0, options: SQLExportOptions(table: "t`x")) },
                             columns: [col("we`ird", .text)], batches: [[[.text("a")]]])
        #expect(out == "INSERT INTO `t``x` (`we``ird`) VALUES\n('a');\n")
    }
}

@Suite struct MarkdownAndClipboardTests {
    let cols = [col("id", .integer), col("note", .text)]
    let rows: [Row] = [[.text("1"), .text("a|b")], [.text("2"), .null], [.text("3"), .text("l1\nl2")]]

    @Test func markdown() {
        let out = ClipboardFormat.markdown.render(columns: cols, rows: rows)
        #expect(out == "| id | note |\n| :--- | :--- |\n| 1 | a\\|b |\n| 2 | null |\n| 3 | l1<br>l2 |")
    }

    /// The shape DataGrip's Markdown extractor gives one copied row (made-up values).
    @Test func markdownLikeDataGrip() {
        let columns = [col("id", .integer), col("time_period", .integer), col("unit_name", .text), col("amount", .decimal),
                       col("notes", .json), col("posted_at", .datetime), col("reversed_at", .datetime)]
        let row: Row = [.text("42"), .text("202601"), .text("FICTION"), .text("12.5000"),
                        .text("{\"fx\": {\"EUR\": \"1\"}}"), .text("2026-01-02 03:04:05"), .null]
        let out = ClipboardFormat.markdown.render(columns: columns, rows: [row])
        #expect(out == """
        | id | time\\_period | unit\\_name | amount | notes | posted\\_at | reversed\\_at |
        | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
        | 42 | 202601 | FICTION | 12.5000 | {"fx": {"EUR": "1"}} | 2026-01-02 03:04:05 | null |
        """)
    }

    @Test func markdownEscapes() {
        #expect(MarkdownWriter.escape("a_b|c*d`e\\f") == "a\\_b\\|c\\*d\\`e\\\\f")
        #expect(MarkdownWriter.escape("one\r\ntwo\nthree") == "one<br>two<br>three")
    }

    @Test func tsvIsDefaultForCopyWithoutHeader() {
        #expect(ClipboardFormat.tsv.render(columns: cols, rows: [[.text("1"), .text("a")], [.text("2"), .null]]) == "1\ta\n2\t")
        #expect(ClipboardFormat.tsv.render(columns: cols, rows: [[.text("1"), .text("a")]], includeHeader: true) == "id\tnote\n1\ta")
    }

    @Test func tsvOneCellHasNoTrailingNewline() {
        #expect(ClipboardFormat.tsv.render(columns: [cols[1]], rows: [[.text("hello")]]) == "hello")
    }

    @Test func csvClipboard() {
        #expect(ClipboardFormat.csv.render(columns: cols, rows: [[.text("1"), .text("a,b")]], includeHeader: true) == "id,note\n1,\"a,b\"")
    }

    @Test func jsonClipboard() {
        let out = ClipboardFormat.json.render(columns: cols, rows: [[.text("1"), .text("a")]])
        #expect(out == "[\n  {\"id\":1,\"note\":\"a\"}\n]\n")
        #expect(ClipboardFormat.jsonLines.render(columns: cols, rows: [[.text("1"), .text("a")]]) == "{\"id\":1,\"note\":\"a\"}\n")
    }

    @Test func sqlClipboard() {
        let out = ClipboardFormat.sql(table: "t").render(columns: cols, rows: [[.text("1"), .text("a")]])
        #expect(out == "INSERT INTO `t` (`id`,`note`) VALUES\n(1,'a');\n")
    }

    @Test func emptySelection() {
        #expect(ClipboardFormat.tsv.render(columns: cols, rows: []) == "")
    }
}
