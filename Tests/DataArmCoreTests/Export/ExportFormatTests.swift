import Foundation
import Testing
@testable import DataArmCore

private func column(_ name: String, _ kind: ColumnKind = .text) -> ResultColumn {
    ResultColumn(name: name, typeName: kind.rawValue.uppercased(), kind: kind)
}

private let cols = [column("id", .integer), column("name"), column("score", .decimal)]
private let sample: [Row] = [
    [.text("1"), .text("ann"), .text("1.50")],
    [.text("2"), .text("b,o|b"), .null],
    [.text("3"), .text("say \"hi\"\nthere"), .text("12345678901234567890.123")],
    [.text("4"), .text(""), .text("0")],
]

/// Runs the whole job path (layers, writer, destination) on rows in memory and returns the text.
private func text(_ format: ExportFormat, _ options: ExportOptions = ExportOptions(),
                  columns: [ResultColumn] = cols, rows: [Row] = sample, table: String? = "t") async throws -> String {
    let job = ExportJob(connection: nil, source: .rows(columns: columns, rows: rows, tableName: table),
                        format: format, options: options, destination: .text)
    guard case .finished(let s) = try await job.run(), let t = s.text else { throw DataArmError.invalid("no text") }
    return t
}

private func fileBytes(_ format: ExportFormat, _ options: ExportOptions = ExportOptions(),
                       columns: [ResultColumn] = cols, rows: [Row] = sample) async throws -> (Data, ExportSummary) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-fmt-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("out.\(format.fileExtension)")
    let job = ExportJob(connection: nil, source: .rows(columns: columns, rows: rows, tableName: "t"),
                        format: format, options: options, destination: url)
    guard case .finished(let s) = try await job.run() else { throw DataArmError.invalid("not finished") }
    return (try Data(contentsOf: url), s)
}

private final class DiscardSink: ExportSink {
    func write(_ bytes: [UInt8]) throws {}
    func close() throws {}
}

private struct WellFormed {
    static func check(_ text: String) -> Bool {
        let parser = XMLParser(data: Data(text.utf8))
        return parser.parse()
    }
}

@Suite struct DelimitedFormatTests {
    @Test func csvDefault() async throws {
        let t = try await text(.csv)
        #expect(t == "id,name,score\n1,ann,1.50\n2,\"b,o|b\",\n3,\"say \"\"hi\"\"\nthere\",12345678901234567890.123\n4,,0\n")
    }

    @Test func tsvAndPipeAndSemicolon() async throws {
        #expect(try await text(.tsv).hasPrefix("id\tname\tscore\n1\tann\t1.50\n2\tb,o|b\t\n"))
        let pipe = try await text(.pipe)
        #expect(pipe.hasPrefix("id|name|score\n1|ann|1.50\n2|\"b,o|b\"|\n"))
        #expect(try await text(.semicolon).hasPrefix("id;name;score\n1;ann;1.50\n2;b,o|b;\n"))
    }

    @Test func customMultiCharacterSeparatorAndRowSeparator() async throws {
        var o = ExportOptions()
        o.delimiter = "::"
        o.rowSeparator = .custom
        o.customRowSeparator = "\r\n--\r\n"
        let t = try await text(.custom, o, rows: [[.text("1"), .text("a::b"), .text("x")], [.text("2"), .text("c:d"), .null]])
        #expect(t == "id::name::score\r\n--\r\n1::\"a::b\"::x\r\n--\r\n2::c:d::\r\n--\r\n")
    }

    @Test func crlf() async throws {
        var o = ExportOptions()
        o.rowSeparator = .crlf
        #expect(try await text(.csv, o, rows: [sample[0]]) == "id,name,score\r\n1,ann,1.50\r\n")
    }

    @Test func quotePolicies() async throws {
        var o = ExportOptions()
        o.quotePolicy = .always
        o.nullText = "NULL"
        let always = try await text(.csv, o, rows: [sample[1], sample[3]])
        #expect(always == "\"id\",\"name\",\"score\"\n\"2\",\"b,o|b\",NULL\n\"4\",\"\",\"0\"\n")
        o.quotePolicy = .never
        let never = try await text(.csv, o, rows: [sample[1]])
        #expect(never == "id,name,score\n2,b,o|b,NULL\n")
    }

    @Test func quoteCharacterAndEscapeStyle() async throws {
        var o = ExportOptions()
        o.quoteCharacter = "'"
        let single = try await text(.csv, o, rows: [[.text("1"), .text("it's, ok"), .text("x")]])
        #expect(single == "id,name,score\n1,'it''s, ok',x\n")
        o.quoteEscape = .backslash
        let slash = try await text(.csv, o, rows: [[.text("1"), .text("it's, a\\b"), .text("x")]])
        #expect(slash == "id,name,score\n1,'it\\'s, a\\\\b',x\n")
        o.quoteCharacter = ""
        #expect(try await text(.csv, o, rows: [[.text("1"), .text("a,b"), .text("x")]]) == "id,name,score\n1,a,b,x\n")
    }

    @Test func nullTextHeaderRowNumbersTrim() async throws {
        var o = ExportOptions()
        o.nullText = "\\N"
        o.includeHeader = false
        o.addRowNumbers = true
        o.trimValues = true
        let t = try await text(.csv, o, rows: [[.text("1"), .text("  padded  "), .null], [.text("2"), .null, .text("3")]])
        #expect(t == "1,1,padded,\\N\n2,2,\\N,3\n")
        o.includeHeader = true
        o.addRowNumbers = true
        #expect(try await text(.csv, o, rows: [sample[0]]).hasPrefix("#,id,name,score\n1,1,ann,1.50\n"))
    }

    @Test func binaryFormats() async throws {
        let c = [column("b", .binary)]
        let rows: [Row] = [[.bytes(Data([0xDE, 0xAD]))], [.bytes(Data())]]
        #expect(try await text(.csv, columns: c, rows: rows) == "b\n0xDEAD\n\n")
        var o = ExportOptions()
        o.binary = .base64
        #expect(try await text(.csv, o, columns: c, rows: rows) == "b\n3q0=\n\n")
        o.binary = .skip
        #expect(try await text(.csv, o, columns: c, rows: rows) == "b\n\n\n")
    }

    @Test func unicodeAndLongText() async throws {
        let long = String(repeating: "x,y ", count: 2_500)
        let t = try await text(.csv, columns: [column("a")], rows: [[.text("日本語 🙂")], [.text(long)]])
        #expect(t == "a\n日本語 🙂\n\"\(long)\"\n")
    }

    @Test func selectedColumnsInTheChosenOrder() async throws {
        var o = ExportOptions()
        o.columnNames = ["score", "id"]
        #expect(try await text(.csv, o, rows: [sample[0]]) == "score,id\n1.50,1\n")
        o.columnNames = ["nope"]
        await expectDataArmError({ try await text(.csv, o) }) { if case .invalid = $0 { return true } else { return false } }
        o.columnNames = []
        await expectDataArmError({ try await text(.csv, o) }) { if case .invalid = $0 { return true } else { return false } }
    }

    @Test func transpose() async throws {
        var o = ExportOptions()
        o.transpose = true
        let t = try await text(.csv, o, rows: [sample[0], sample[3]])
        #expect(t == "column,1,2\nid,1,4\nname,ann,\nscore,1.50,0\n")
    }

    @Test func transposeRefusesBigResults() async throws {
        var o = ExportOptions()
        o.transpose = true
        let rows = (0..<1_001).map { Row([.text("\($0)")]) }
        await expectDataArmError({ try await text(.csv, o, columns: [column("a")], rows: rows) }) {
            if case .invalid = $0 { return true } else { return false }
        }
    }
}

@Suite struct EncodingTests {
    @Test func utf8WithBOM() async throws {
        var o = ExportOptions()
        o.encoding = .utf8BOM
        let (data, _) = try await fileBytes(.csv, o, columns: [column("a")], rows: [[.text("é")]])
        #expect(Array(data.prefix(3)) == [0xEF, 0xBB, 0xBF])
        #expect(String(decoding: data.dropFirst(3), as: UTF8.self) == "a\né\n")
    }

    @Test func utf16LittleEndianWithBOM() async throws {
        var o = ExportOptions()
        o.encoding = .utf16LE
        let (data, _) = try await fileBytes(.csv, o, columns: [column("a")], rows: [[.text("é🙂")]])
        #expect(Array(data.prefix(2)) == [0xFF, 0xFE])
        #expect(String(data: data.dropFirst(2), encoding: .utf16LittleEndian) == "a\né🙂\n")
    }

    @Test func latin1ReplacesAndCounts() async throws {
        var o = ExportOptions()
        o.encoding = .latin1
        let (data, summary) = try await fileBytes(.csv, o, columns: [column("a")], rows: [[.text("café ☃ 日本")]])
        #expect(Array(data) == Array("a\ncaf".utf8) + [0xE9] + Array(" ? ??\n".utf8))
        #expect(summary.warnings.count == 1)
        #expect(summary.warnings[0].hasPrefix("3 characters"))
    }

    @Test func characterSplitAcrossChunksSurvives() {
        let sink = MemorySink()
        let enc = try! EncodingSink(sink, encoding: .utf16LE)
        let bytes = Array("a🙂b".utf8)
        try! enc.write(Array(bytes[0..<3]))
        try! enc.write(Array(bytes[3...]))
        try! enc.close()
        #expect(String(data: Data(sink.bytes.dropFirst(2)), encoding: .utf16LittleEndian) == "a🙂b")
    }
}

@Suite struct JSONFormatTests {
    @Test func prettyObjectsParse() async throws {
        var o = ExportOptions()
        o.prettyJSON = true
        let t = try await text(.json, o)
        #expect(t.hasPrefix("[\n  {\n    \"id\": 1,\n    \"name\": \"ann\","))
        let parsed = try JSONSerialization.jsonObject(with: Data(t.utf8)) as! [[String: Any]]
        #expect(parsed.count == 4)
        #expect(parsed[1]["score"] is NSNull)
        #expect(parsed[2]["name"] as? String == "say \"hi\"\nthere")
    }

    @Test func arraysWithSeparateHeader() async throws {
        var o = ExportOptions()
        o.jsonArrays = true
        let t = try await text(.json, o)
        let parsed = try JSONSerialization.jsonObject(with: Data(t.utf8)) as! [String: Any]
        #expect(parsed["columns"] as? [String] == ["id", "name", "score"])
        let rows = parsed["rows"] as! [[Any]]
        #expect(rows.count == 4)
        #expect(rows[0][0] as? Int == 1)
        #expect(rows[1][2] is NSNull)
        // empty result
        let empty = try await text(.json, o, rows: [])
        let emptyRows = (try JSONSerialization.jsonObject(with: Data(empty.utf8)) as! [String: Any])["rows"] as! [Any]
        #expect(emptyRows.isEmpty)
    }

    @Test func linesStayOnOneLineEvenWhenPretty() async throws {
        var o = ExportOptions()
        o.prettyJSON = true
        let t = try await text(.jsonLines, o)
        #expect(t.split(separator: "\n", omittingEmptySubsequences: false).count == 5) // four rows and the empty piece after the last line break
        #expect(t.hasPrefix("{\"id\":1,\"name\":\"ann\""))
    }
}

@Suite struct SQLFormatTests {
    @Test func insertVariants() async throws {
        var o = ExportOptions()
        o.rowsPerStatement = 2
        let plain = try await text(.sqlInsert, o, rows: [sample[0], sample[1], sample[3]])
        #expect(plain == "INSERT INTO `t` (`id`,`name`,`score`) VALUES\n(1,'ann',1.50),\n(2,'b,o|b',NULL);\nINSERT INTO `t` (`id`,`name`,`score`) VALUES\n(4,'',0);\n")
        o.insertVerb = .insertIgnore
        o.includeColumnList = false
        o.targetTable = "other"
        #expect(try await text(.sqlInsert, o, rows: [sample[0]]) == "INSERT IGNORE INTO `other` VALUES\n(1,'ann',1.50);\n")
        o.insertVerb = .replace
        #expect(try await text(.sqlInsert, o, rows: [sample[0]]).hasPrefix("REPLACE INTO `other` VALUES"))
    }

    @Test func updateWithTwoColumnKey() async throws {
        var o = ExportOptions()
        o.keyColumns = ["id", "name"]
        let t = try await text(.sqlUpdate, o, rows: [sample[0], [.text("5"), .null, .text("7")]])
        #expect(t == "UPDATE `t` SET `score` = 1.50 WHERE `id` = 1 AND `name` = 'ann';\n"
                   + "UPDATE `t` SET `score` = 7 WHERE `id` = 5 AND `name` IS NULL;\n")
    }

    @Test func updateRefusesWithoutKeys() async throws {
        await expectDataArmError({ try await text(.sqlUpdate) }) {
            if case .invalid(let m) = $0 { return m.contains("key columns") } else { return false }
        }
        var o = ExportOptions()
        o.keyColumns = ["missing"]
        await expectDataArmError({ try await text(.sqlUpdate, o) }) { if case .invalid = $0 { return true } else { return false } }
        o.keyColumns = ["id", "name", "score"]
        await expectDataArmError({ try await text(.sqlUpdate, o) }) { if case .invalid = $0 { return true } else { return false } }
    }
}

@Suite struct DocumentFormatTests {
    private let nasty: [Row] = [
        [.text("1"), .text("<b>&\"'</b>\nline"), .null],
        [.text("2"), .text("ctrl\u{01}char\u{0}nul"), .text("3")],
        [.text("3"), .text("日本語 🙂"), .text("4")],
    ]

    @Test func htmlIsWellFormedAndEscaped() async throws {
        let t = try await text(.html, rows: nasty)
        #expect(WellFormed.check(t))
        #expect(t.contains("<thead>"))
        #expect(t.contains("&lt;b&gt;&amp;\"'&lt;/b&gt;<br/>line"))
        #expect(!t.contains("<b>"))
        #expect(t.contains("NULL</td>"))
    }

    @Test func htmlTransposed() async throws {
        var o = ExportOptions()
        o.transpose = true
        let t = try await text(.html, o, rows: nasty)
        #expect(WellFormed.check(t))
        #expect(t.contains("<th style=\"border:1px solid #ccc;padding:4px 8px;vertical-align:top;background:#f2f2f2;text-align:left\">column</th>"))
    }

    final class Collector: NSObject, XMLParserDelegate {
        var rows: [[(name: String, value: String, attrs: [String: String])]] = []
        private var current: [(name: String, value: String, attrs: [String: String])] = []
        private var text = ""
        private var attrs: [String: String] = [:]
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            text = ""
            attrs = a
        }
        func parser(_ parser: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "col" { current.append((attrs["name"] ?? "", text, attrs)) }
            if name == "row" { rows.append(current); current = [] }
        }
    }

    @Test func xmlIsWellFormedAndKeepsValues() async throws {
        let t = try await text(.xml, rows: nasty)
        let parser = XMLParser(data: Data(t.utf8))
        let c = Collector()
        parser.delegate = c
        #expect(parser.parse())
        #expect(c.rows.count == 3)
        #expect(c.rows[0][1].value == "<b>&\"'</b>\nline")
        #expect(c.rows[0][2].attrs["null"] == "true")
        // Control characters cannot be XML text, so that value is base64 and says so.
        #expect(c.rows[1][1].attrs["encoding"] == "base64")
        #expect(Data(base64Encoded: c.rows[1][1].value) == Data("ctrl\u{01}char\u{0}nul".utf8))
        #expect(c.rows[2][1].value == "日本語 🙂")
    }

    @Test func xmlBinaryIsBase64() async throws {
        let t = try await text(.xml, columns: [column("b", .binary)], rows: [[.bytes(Data([1, 2, 3]))]])
        #expect(t.contains("<col name=\"b\" encoding=\"base64\">AQID</col>"))
        #expect(WellFormed.check(t))
    }

    @Test func markdown() async throws {
        let t = try await text(.markdown, rows: [sample[1]])
        #expect(t == "| id | name | score |\n| :--- | :--- | :--- |\n| 2 | b,o\\|b | null |\n")
    }
}

@Suite struct ValueListTests {
    @Test func whereInAndCommaList() {
        let v: [CellValue] = [.text("a'b"), .null, .text("c")]
        #expect(ValueList.whereIn(v, kind: .text) == "('a\\'b', 'c')")
        #expect(ValueList.whereIn([.text("1"), .text("2")], kind: .integer) == "(1, 2)")
        #expect(ValueList.commaSeparated(v) == "a'b, NULL, c")
    }
}

@Suite struct PresetTests {
    @Test func roundTrip() {
        var o = ExportOptions()
        o.delimiter = "::"
        o.quotePolicy = .always
        o.encoding = .utf16LE
        o.nullText = "\\N"
        o.columnNames = ["a"]
        let preset = ExportPreset(name: "Finance CSV", format: .custom, options: ExportPresets.portable(o))
        let back = ExportPresets.decode(ExportPresets.encode([preset]))
        #expect(back == [preset])
        #expect(back[0].options.columnNames == nil)
        #expect(back[0].options.delimiter == "::")
        #expect(ExportPresets.decode("garbage").isEmpty)
        #expect(ExportPresets.decode(nil).isEmpty)
    }
}

@Suite struct ScopeTests {
    @Test func rowsInMemoryNeedNoDatabaseAndReportProgress() async throws {
        final class Seen: @unchecked Sendable { var last: ExportProgress? }
        let seen = Seen()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-scope-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = (0..<5_000).map { Row([.text("\($0)")]) }
        let url = dir.appendingPathComponent("m.csv")
        let job = ExportJob(connection: nil, source: .rows(columns: [column("n", .integer)], rows: rows, tableName: "m"),
                            format: .csv, destination: url, progressInterval: .zero, onProgress: { seen.last = $0 })
        guard case .finished(let s) = try await job.run() else { Issue.record("not finished"); return }
        #expect(s.rows == 5_000)
        #expect(seen.last?.expectedRows == 5_000)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 5_001)
        #expect(lines.last == "4999")
    }

    @Test func cancelledRowsLeaveNoFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-scope-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = ExportJob(connection: nil, source: .rows(columns: [column("n")], rows: [[.text("1")]], tableName: nil),
                            format: .csv, destination: dir.appendingPathComponent("c.csv"))
        await job.cancel()
        #expect(try await job.run() == .cancelled)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty)
    }

    @Test func clipboardSizeGuard() throws {
        // The job uses this sink with a 50 MB limit; a tiny limit shows the same refusal without 50 MB of text.
        let sink = CountingSink(MemorySink(), limit: 10)
        try sink.write(Array("0123456789".utf8))
        #expect(throws: DataArmError.self) { try sink.write([0x41]) }
        #expect(ExportJob.clipboardByteLimit == 50_000_000)
        #expect(ExportJob.clipboardRowLimit == 100_000)
    }

    @Test func excelCannotGoToTheClipboard() async throws {
        await expectDataArmError({ try await text(.excel) }) { if case .invalid = $0 { return true } else { return false } }
    }
}

@Suite struct ExcelTests {
    private func run(_ args: [String], _ launch: String = "/usr/bin/unzip") throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func write(_ columns: [ResultColumn], _ rows: [Row], includeHeader: Bool = true) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-xlsx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("out.xlsx")
        var o = ExportOptions()
        o.includeHeader = includeHeader
        let job = ExportJob(connection: nil, source: .rows(columns: columns, rows: rows, tableName: "Orders: 2026"),
                            format: .excel, options: o, destination: url)
        guard case .finished = try await job.run() else { throw DataArmError.invalid("not finished") }
        return url
    }

    @Test func archiveIsValidAndSheetParses() async throws {
        let rows: [Row] = [
            [.text("1"), .text("ann & <co>"), .text("1.50"), .text("2026-11-18")],
            [.text("12345678901234567890"), .text("ctrl\u{01}x"), .text("0.1234567890123456789"), .null],
            [.text("-7"), .text(" lead"), .text("1e5"), .bytes(Data([0xAB]))],
        ]
        let url = try await write([column("id", .integer), column("name"), column("amt", .decimal), column("d", .date)], rows)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let (status, out) = try run(["-t", url.path])
        #expect(status == 0, "\(out)")
        #expect(out.contains("No errors detected"))

        let (s2, sheet) = try run(["-p", url.path, "xl/worksheets/sheet1.xml"])
        #expect(s2 == 0)
        #expect(WellFormed.check(sheet))
        #expect(sheet.contains("<pane ySplit=\"1\""))
        #expect(sheet.contains("<c r=\"A2\"><v>1</v></c>"))
        // Too many digits for Excel's numbers: stays text, so the id is not rounded.
        #expect(sheet.contains("<c r=\"A3\" t=\"inlineStr\"><is><t xml:space=\"preserve\">12345678901234567890</t></is></c>"))
        #expect(sheet.contains("<c r=\"C3\" t=\"inlineStr\""))
        #expect(sheet.contains("<c r=\"C4\"><v>1e5</v></c>"))
        #expect(sheet.contains("ann &amp; &lt;co&gt;"))
        #expect(sheet.contains("ctrl_x0001_x"))
        #expect(sheet.contains("<c r=\"A1\" t=\"inlineStr\" s=\"1\">"))
        #expect(sheet.contains("0xAB"))
        // dates stay text
        #expect(sheet.contains("<c r=\"D2\" t=\"inlineStr\""))

        let (s3, wb) = try run(["-p", url.path, "xl/workbook.xml"])
        #expect(s3 == 0)
        #expect(wb.contains("name=\"Orders 2026\""))
        for part in ["\\[Content_Types\\].xml", "_rels/.rels", "xl/_rels/workbook.xml.rels", "xl/styles.xml"] {
            let (st, body) = try run(["-p", url.path, part])
            #expect(st == 0 && WellFormed.check(body), "\(part)")
        }
    }

    @Test func secondReaderPython() async throws {
        let url = try await write([column("id", .integer), column("name")],
                                  (1...50).map { [.text("\($0)"), .text("name \($0)")] })
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let script = """
            import sys, zipfile, re
            z = zipfile.ZipFile(sys.argv[1])
            assert z.testzip() is None
            names = z.namelist()
            sheet = z.read('xl/worksheets/sheet1.xml').decode()
            print(len(names), len(re.findall('<row ', sheet)), 'name 50' in sheet)
            """
        let (status, out) = try run(["-I", "-c", script, url.path], "/opt/homebrew/bin/python3")
        #expect(status == 0, "\(out)")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "6 51 True")
    }

    @Test func noHeaderMeansNoFrozenPane() async throws {
        let url = try await write([column("a")], [[.text("x")]], includeHeader: false)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (_, sheet) = try run(["-p", url.path, "xl/worksheets/sheet1.xml"])
        #expect(!sheet.contains("<pane"))
        #expect(sheet.contains("<row r=\"1\"><c r=\"A1\""))
    }

    @Test func columnLetters() {
        #expect(XLSXWriter.columnLetters(0) == "A")
        #expect(XLSXWriter.columnLetters(25) == "Z")
        #expect(XLSXWriter.columnLetters(26) == "AA")
        #expect(XLSXWriter.columnLetters(701) == "ZZ")
        #expect(XLSXWriter.columnLetters(702) == "AAA")
        #expect(XLSXWriter.columnLetters(16_383) == "XFD")
    }

    @Test func exactNumbers() {
        #expect(XLSXWriter.isExactNumber("123456789012345"))
        #expect(!XLSXWriter.isExactNumber("1234567890123456"))
        #expect(XLSXWriter.isExactNumber("0.000000000000001"))
        #expect(!XLSXWriter.isExactNumber("abc"))
    }

    @Test func tooManyColumnsIsRefused() async throws {
        let columns = (0..<16_385).map { column("c\($0)") }
        await expectDataArmError({ try await self.write(columns, []) }) { if case .invalid(let m) = $0 { return m.contains("16384") } else { return false } }
    }

    @Test func tooLongCellIsRefusedAndLeavesNoFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-xlsx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = ExportJob(connection: nil,
                            source: .rows(columns: [column("a")], rows: [[.text(String(repeating: "x", count: 32_768))]], tableName: "t"),
                            format: .excel, destination: dir.appendingPathComponent("o.xlsx"))
        await expectDataArmError({ try await job.run() }) { if case .invalid(let m) = $0 { return m.contains("32767") } else { return false } }
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty)
        // exactly at the limit is fine
        let ok = ExportJob(connection: nil,
                           source: .rows(columns: [column("a")], rows: [[.text(String(repeating: "x", count: 32_767))]], tableName: "t"),
                           format: .excel, destination: dir.appendingPathComponent("o.xlsx"))
        guard case .finished = try await ok.run() else { Issue.record("not finished"); return }
    }

    @Test func moreThanTheRowLimitIsRefused() throws {
        // The real limit is a million rows; the writer takes a small one so the test stays quick.
        let w = XLSXWriter(sink: MemorySink(), includeHeader: true, sheetName: "t", rowLimit: 100)
        try w.begin(columns: [column("a", .integer)])
        try w.write(rows: [Row](repeating: [.text("1")], count: 99))
        #expect(throws: DataArmError.self) { try w.write(rows: [[.text("1")]]) }
        #expect(XLSXWriter.maxRows == 1_048_576)
    }

    /// Off by default: a million rows churn enough memory to disturb LongQueryTests, which measures the whole
    /// process. Run with DATAARM_EXPORT_BENCH=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DATAARM_EXPORT_BENCH"] == "1"))
    func exactlyTheRowLimitWorks() throws {
        // Batches are reused, so a million rows never sit in memory at once.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-xlsx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("max.xlsx")
        let w = XLSXWriter(sink: try FileSink(url: url))
        try w.begin(columns: [column("a", .integer)])
        let batch = [Row](repeating: [.text("1")], count: 1_000)
        for _ in 0..<1_048 { try w.write(rows: batch) }
        try w.write(rows: [Row](repeating: [.text("1")], count: XLSXWriter.maxRows - 1 - 1_048_000))
        try w.finish()
        let (status, out) = try run(["-t", url.path])
        #expect(status == 0, "\(out)")
        let tooMany = XLSXWriter(sink: DiscardSink())
        try tooMany.begin(columns: [column("a", .integer)])
        for _ in 0..<1_048 { try tooMany.write(rows: batch) }
        try tooMany.write(rows: [Row](repeating: [.text("1")], count: 575))
        #expect(throws: DataArmError.self) { try tooMany.write(rows: [[.text("1")]]) }
    }
}
