import Foundation

/// Reads what someone pasted into a grid: TSV, CSV, a Markdown table, a JSON array of objects, or one value.
/// Pure text work; the grid decides where the cells go.
public enum ClipboardParser {
    public enum Format: Equatable, Sendable {
        case single, tsv, csv, markdown, json
    }

    public struct Table: Equatable, Sendable {
        public var format: Format
        /// Column names when the text carried them (Markdown and JSON always do). Nil means map by position.
        public var header: [String]?
        public var rows: [[String]]

        public init(format: Format, header: [String]? = nil, rows: [[String]]) {
            self.format = format
            self.header = header
            self.rows = rows
        }
    }

    /// Parses `text`. A first row of TSV or CSV whose cells all equal `columnNames` (ignoring case) becomes the
    /// header, so pasting a copy-with-header maps by name.
    public static func parse(_ text: String, columnNames: [String] = []) -> Table {
        var text = text
        while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
        if let json = parseJSON(text) { return json }
        let lines = text.components(separatedBy: "\n")
        if let markdown = parseMarkdown(lines) { return markdown }
        if text.contains("\t") {
            return withHeader(Table(format: .tsv, rows: splitDelimited(text, delimiter: "\t")), columnNames)
        }
        if !text.contains("\n") { return Table(format: .single, rows: [[text]]) }
        let csv = splitDelimited(text, delimiter: ",")
        if let width = csv.first?.count, width > 1, csv.allSatisfy({ $0.count == width }) {
            return withHeader(Table(format: .csv, rows: csv), columnNames)
        }
        // Several lines and nothing else: one value per line, down a column.
        return Table(format: .single, rows: lines.map { [$0.replacingOccurrences(of: "\r", with: "")] })
    }

    /// `null`, `<null>`, `NULL` and `\N`: pasted as SQL NULL into a nullable column.
    public static func isNullLiteral(_ s: String) -> Bool {
        s == "null" || s == "NULL" || s == "<null>" || s == "\\N"
    }

    private static func withHeader(_ table: Table, _ names: [String]) -> Table {
        guard !names.isEmpty, let first = table.rows.first, !first.isEmpty else { return table }
        let known = Set(names.map { $0.lowercased() })
        guard first.allSatisfy({ known.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) }) else { return table }
        var out = table
        out.header = first.map { $0.trimmingCharacters(in: .whitespaces) }
        out.rows.removeFirst()
        return out
    }

    // MARK: Delimited

    /// Splits TSV or CSV: double-quoted fields may hold the delimiter, line breaks and "" for a quote.
    public static func splitDelimited(_ text: String, delimiter: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var atFieldStart = true
        var chars = Array(text)
        if chars.last == "\r" { chars.removeLast() }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" { field.append("\""); i += 2; continue }
                    quoted = false
                } else {
                    field.append(c)
                }
            } else if c == "\"", atFieldStart {
                quoted = true
                atFieldStart = false
            } else if c == delimiter {
                row.append(field)
                field = ""
                atFieldStart = true
            } else if c == "\n" || c == "\r\n" {
                row.append(field)
                rows.append(row)
                row = []
                field = ""
                atFieldStart = true
            } else if c == "\r" {
                // a lone CR before LF is part of a CRLF line end
            } else {
                field.append(c)
                atFieldStart = false
            }
            i += 1
        }
        row.append(field)
        rows.append(row)
        return rows
    }

    // MARK: Markdown

    private static func parseMarkdown(_ lines: [String]) -> Table? {
        guard lines.count >= 2 else { return nil }
        let first = lines[0].trimmingCharacters(in: .whitespaces)
        let second = lines[1].trimmingCharacters(in: .whitespaces)
        guard first.hasPrefix("|"), second.hasPrefix("|"),
              second.allSatisfy({ "|-: ".contains($0) }), second.contains("-") else { return nil }
        let header = markdownCells(first)
        let rows = lines.dropFirst(2).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(markdownCells)
        return Table(format: .markdown, header: header, rows: rows)
    }

    /// Cells of one Markdown row, unescaped: `\|` `\_` `\*` `` \` `` `\\` and `<br>` as a line break.
    static func markdownCells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for c in text {
            if escaped {
                cell.append(c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "|" {
                cells.append(cell)
                cell = ""
            } else {
                cell.append(c)
            }
        }
        if escaped { cell.append("\\") }
        cells.append(cell)
        return cells.map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "<br>", with: "\n")
        }
    }

    // MARK: JSON

    private static func parseJSON(_ text: String) -> Table? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], !array.isEmpty else { return nil }
        // Keys in the order they first appear in the text, which JSONSerialization does not keep.
        var keys: [String] = []
        for object in array { for key in object.keys where !keys.contains(key) { keys.append(key) } }
        keys.sort { (trimmed.range(of: "\"\($0)\"")?.lowerBound ?? trimmed.endIndex) < (trimmed.range(of: "\"\($1)\"")?.lowerBound ?? trimmed.endIndex) }
        let rows = array.map { object in keys.map { key -> String in
            guard let value = object[key] else { return "null" }
            switch value {
            case is NSNull: return "null"
            case let s as String: return s
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "1" : "0" }
                return n.stringValue
            default:
                guard let nested = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "" }
                return String(decoding: nested, as: UTF8.self)
            }
        } }
        return Table(format: .json, header: keys, rows: rows)
    }
}
