import Foundation

/// A real, minimal Excel workbook: one sheet, inline strings (so rows stream and no string table is kept),
/// a bold frozen header row. Numbers are numeric cells only when Excel will keep them exact
/// (a plain number of at most 15 significant digits); everything else, ids, long decimals and dates, is text.
///
/// Limits are Excel's own: 1,048,576 rows, 16,384 columns, 32,767 characters in a cell. Going over any of them
/// stops the export with a message; the file is never written broken. The sheet's XML may not reach 4 GB.
public final class XLSXWriter: ExportWriter {
    public static let maxRows = 1_048_576
    public static let maxColumns = 16_384
    public static let maxCellCharacters = 32_767

    private let zip: ZipWriter
    private let includeHeader: Bool
    private let sheetName: String
    private var kinds: [ColumnKind] = []
    private var letters: [[UInt8]] = []
    private var buffer: [UInt8] = []
    private var rowNumber = 0
    private var names: [String] = []
    private let rowLimit: Int

    public convenience init(sink: ExportSink, includeHeader: Bool = true, sheetName: String = "Sheet1") {
        self.init(sink: sink, includeHeader: includeHeader, sheetName: sheetName, rowLimit: Self.maxRows)
    }

    /// Tests use a small limit to reach the refusal without writing a million rows.
    init(sink: ExportSink, includeHeader: Bool, sheetName: String, rowLimit: Int) {
        self.rowLimit = rowLimit
        zip = ZipWriter(sink: sink)
        self.includeHeader = includeHeader
        self.sheetName = XLSXWriter.cleanSheetName(sheetName)
        buffer.reserveCapacity(80 * 1024)
    }

    public func begin(columns: [ResultColumn]) throws {
        guard columns.count <= Self.maxColumns else {
            throw DataArmError.invalid("Excel can hold at most \(Self.maxColumns) columns and this has \(columns.count). "
                + "Untick some columns, or export to CSV.")
        }
        kinds = columns.map(\.kind)
        names = columns.map(\.name)
        letters = (0..<columns.count).map { Array(Self.columnLetters($0).utf8) }

        try zip.addStored(name: "[Content_Types].xml", data: Array("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>
            """.utf8))
        try zip.addStored(name: "_rels/.rels", data: Array("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
            """.utf8))
        try zip.addStored(name: "xl/workbook.xml", data: Array("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="\(MarkupText.escape(sheetName, attribute: true))" sheetId="1" r:id="rId1"/></sheets></workbook>
            """.utf8))
        try zip.addStored(name: "xl/_rels/workbook.xml.rels", data: Array("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
            """.utf8))
        try zip.addStored(name: "xl/styles.xml", data: Array("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
            """.utf8))

        try zip.beginDeflated(name: "xl/worksheets/sheet1.xml")
        var head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        head += "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
        if includeHeader {
            head += "<sheetViews><sheetView workbookViewId=\"0\"><pane ySplit=\"1\" topLeftCell=\"A2\" activePane=\"bottomLeft\" state=\"frozen\"/></sheetView></sheetViews>"
        }
        head += "<sheetFormatPr defaultRowHeight=\"15\" defaultColWidth=\"16\"/><sheetData>"
        buffer += Array(head.utf8)
        if includeHeader {
            rowNumber = 1
            buffer += Array("<row r=\"1\">".utf8)
            for (i, name) in names.enumerated() { try stringCell(i, name, style: 1) }
            buffer += Array("</row>".utf8)
        }
        try flushIfNeeded()
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            rowNumber += 1
            guard rowNumber <= rowLimit else {
                throw DataArmError.invalid("Excel can hold at most \(rowLimit - (includeHeader ? 1 : 0)) rows below the header "
                    + "(\(rowLimit) in all). Export to CSV, or filter the data first.")
            }
            buffer += Array("<row r=\"\(rowNumber)\">".utf8)
            for (i, value) in row.enumerated() where i < kinds.count {
                switch value {
                case .null: break
                case .text(let s):
                    if kinds[i].isNumeric, Self.isExactNumber(s) {
                        buffer += Array("<c r=\"".utf8) + letters[i] + Array("\(rowNumber)\"><v>\(s)</v></c>".utf8)
                    } else {
                        try stringCell(i, s, style: 0)
                    }
                case .bytes(let d):
                    try stringCell(i, SQLQuote.hex(d), style: 0)
                }
            }
            buffer += Array("</row>".utf8)
            try flushIfNeeded()
        }
    }

    public func finish() throws {
        buffer += Array("</sheetData></worksheet>".utf8)
        try zip.write(buffer)
        buffer.removeAll()
        try zip.endDeflated()
        try zip.finish()
    }

    // MARK: Cells

    private func stringCell(_ column: Int, _ text: String, style: Int) throws {
        guard text.count <= Self.maxCellCharacters else {
            throw DataArmError.invalid("A value in column \(names[column]), row \(rowNumber), has \(text.count) characters. "
                + "Excel cells hold at most \(Self.maxCellCharacters). Untick that column, or export to CSV.")
        }
        buffer += Array("<c r=\"".utf8) + letters[column] + Array("\(rowNumber)\" t=\"inlineStr\"".utf8)
        if style != 0 { buffer += Array(" s=\"\(style)\"".utf8) }
        buffer += Array("><is><t xml:space=\"preserve\">".utf8)
        buffer += Array(Self.escapeCell(text).utf8)
        buffer += Array("</t></is></c>".utf8)
    }

    private func flushIfNeeded() throws {
        if buffer.count >= 64 * 1024 {
            try zip.write(buffer)
            buffer.removeAll(keepingCapacity: true)
        }
    }

    // MARK: Helpers

    /// Control characters XML cannot hold are written the way Excel itself writes them, `_x0001_`.
    static func escapeCell(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count + 8)
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default:
                let v = u.value
                if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0xFFFE || v == 0xFFFF {
                    out += String(format: "_x%04X_", v)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out
    }

    /// True for a plain number that Excel's 64-bit float keeps exact: at most 15 significant digits.
    static func isExactNumber(_ s: String) -> Bool {
        SQLQuote.isPlainNumber(s) && JSONWriter.significantDigits(s) <= 15
    }

    static func columnLetters(_ index: Int) -> String {
        var n = index
        var out: [UInt8] = []
        repeat {
            out.append(UInt8(65 + n % 26))
            n = n / 26 - 1
        } while n >= 0
        return String(decoding: out.reversed(), as: UTF8.self)
    }

    static func cleanSheetName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "[]:*?/\\")
        var s = String(name.unicodeScalars.filter { !bad.contains($0) })
        s = String(s.prefix(31)).trimmingCharacters(in: CharacterSet(charactersIn: "'").union(.whitespaces))
        return s.isEmpty ? "Sheet1" : s
    }
}
