import Foundation

/// Everything the export sheet can write. Each case maps to one writer.
public enum ExportFormat: String, CaseIterable, Sendable, Codable {
    case csv, tsv, pipe, semicolon, custom
    case json, jsonLines, xml
    case sqlInsert, sqlUpdate
    case excel, html, markdown

    public var title: String {
        switch self {
        case .csv: return "CSV"
        case .tsv: return "TSV"
        case .pipe: return "Pipe-separated"
        case .semicolon: return "Semicolon-separated"
        case .custom: return "Custom delimited"
        case .json: return "JSON"
        case .jsonLines: return "JSON Lines"
        case .xml: return "XML"
        case .sqlInsert: return "SQL INSERT"
        case .sqlUpdate: return "SQL UPDATE"
        case .excel: return "Excel (.xlsx)"
        case .html: return "HTML table"
        case .markdown: return "Markdown table"
        }
    }

    public var fileExtension: String {
        switch self {
        case .csv: return "csv"
        case .tsv: return "tsv"
        case .pipe: return "psv"
        case .semicolon: return "csv"
        case .custom: return "txt"
        case .json: return "json"
        case .jsonLines: return "jsonl"
        case .xml: return "xml"
        case .sqlInsert, .sqlUpdate: return "sql"
        case .excel: return "xlsx"
        case .html: return "html"
        case .markdown: return "md"
        }
    }

    public var isDelimited: Bool {
        switch self {
        case .csv, .tsv, .pipe, .semicolon, .custom: return true
        default: return false
        }
    }

    public var isSQL: Bool { self == .sqlInsert || self == .sqlUpdate }

    /// Excel files are binary, so they cannot go to the clipboard.
    public var isText: Bool { self != .excel }

    /// Formats where rows and columns can be swapped.
    public var canTranspose: Bool { isDelimited || self == .markdown || self == .html }

    /// Formats that have a header row the user can switch off.
    public var hasHeaderOption: Bool { isDelimited || self == .excel }

    /// The separator a preset format fixes. `.custom` uses `ExportOptions.delimiter`.
    func fixedDelimiter(_ custom: String) -> String {
        switch self {
        case .csv: return ","
        case .tsv: return "\t"
        case .pipe: return "|"
        case .semicolon: return ";"
        default: return custom
        }
    }
}

public enum ExportEncoding: String, CaseIterable, Sendable, Codable {
    case utf8, utf8BOM, utf16LE, latin1

    public var title: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf8BOM: return "UTF-8 with BOM"
        case .utf16LE: return "UTF-16 LE with BOM"
        case .latin1: return "ISO-8859-1"
        }
    }
}

public enum QuotePolicy: String, CaseIterable, Sendable, Codable {
    /// Only values that hold the separator, the quote or a line break.
    case asNeeded
    /// Every value that is not NULL.
    case always
    /// Never. A value that holds a separator will break the file; that is the user's choice.
    case never

    public var title: String {
        switch self {
        case .asNeeded: return "As needed"
        case .always: return "Always"
        case .never: return "Never"
        }
    }
}

public enum QuoteEscape: String, CaseIterable, Sendable, Codable {
    /// `"` inside a value becomes `""`.
    case duplicate
    /// `"` inside a value becomes `\"`, and `\` becomes `\\`.
    case backslash

    public var title: String { self == .duplicate ? "Repeat the quote" : "Backslash" }
}

public enum BinaryFormat: String, CaseIterable, Sendable, Codable {
    case hex, base64, skip

    public var title: String {
        switch self {
        case .hex: return "Hex (0x…)"
        case .base64: return "Base64"
        case .skip: return "Leave empty"
        }
    }
}

public enum RowSeparator: String, CaseIterable, Sendable, Codable {
    case lf, crlf, custom

    public var title: String {
        switch self {
        case .lf: return "LF (\\n)"
        case .crlf: return "CRLF (\\r\\n)"
        case .custom: return "Custom"
        }
    }
}

public enum SQLInsertVerb: String, CaseIterable, Sendable, Codable {
    case insert, insertIgnore, replace

    public var title: String {
        switch self {
        case .insert: return "INSERT"
        case .insertIgnore: return "INSERT IGNORE"
        case .replace: return "REPLACE"
        }
    }

    var keyword: String {
        switch self {
        case .insert: return "INSERT INTO"
        case .insertIgnore: return "INSERT IGNORE INTO"
        case .replace: return "REPLACE INTO"
        }
    }
}

/// Every option of every format. A format only reads the ones that belong to it.
public struct ExportOptions: Sendable, Equatable, Codable {
    // Delimited
    /// Used by `.custom`. The other delimited formats fix their own.
    public var delimiter = ","
    public var rowSeparator: RowSeparator = .lf
    public var customRowSeparator = ""
    /// One character, or empty for none.
    public var quoteCharacter = "\""
    public var quotePolicy: QuotePolicy = .asNeeded
    public var quoteEscape: QuoteEscape = .duplicate
    public var nullText = ""
    public var includeHeader = true
    public var addRowNumbers = false
    public var trimValues = false
    public var encoding: ExportEncoding = .utf8
    public var binary: BinaryFormat = .hex
    // JSON
    public var prettyJSON = false
    /// `{"columns": […], "rows": [[…]]}` instead of an array of objects.
    public var jsonArrays = false
    public var bigNumbersAsStrings = false
    // SQL
    public var insertVerb: SQLInsertVerb = .insert
    public var rowsPerStatement = 500
    public var includeCreateTable = false
    public var includeColumnList = true
    /// The table the statements name. Empty means the source table, or `exported_rows` for a query.
    public var targetTable = ""
    /// For SQL UPDATE: the columns in the WHERE clause.
    public var keyColumns: [String] = []
    // All formats
    /// The columns to write, in this order. `nil` means all, as the query returns them.
    public var columnNames: [String]?
    /// Rows become columns. Only for small results.
    public var transpose = false

    public init() {}

    public static let transposeRowLimit = 1_000

    func delimited(for format: ExportFormat) -> DelimitedOptions {
        var o = DelimitedOptions(delimiter: format.fixedDelimiter(delimiter), includeHeader: includeHeader,
                                 nullText: nullText, lineEnding: rowSeparator == .crlf ? .crlf : .lf)
        if rowSeparator == .custom, !customRowSeparator.isEmpty { o.rowSeparator = customRowSeparator }
        o.quote = quoteCharacter
        o.quotePolicy = quotePolicy
        o.quoteEscape = quoteEscape
        o.trim = trimValues
        o.rowNumbers = addRowNumbers
        o.binary = binary
        return o
    }
}

/// A named format and options the user saved.
public struct ExportPreset: Sendable, Equatable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var format: ExportFormat
    public var options: ExportOptions

    public init(id: UUID = UUID(), name: String, format: ExportFormat, options: ExportOptions) {
        self.id = id
        self.name = name
        self.format = format
        self.options = options
    }
}

public enum ExportPresets {
    /// A preset never carries the columns or the table: those belong to one export, not to a way of writing.
    public static func portable(_ options: ExportOptions) -> ExportOptions {
        var o = options
        o.columnNames = nil
        o.keyColumns = []
        o.targetTable = ""
        return o
    }

    public static func encode(_ presets: [ExportPreset]) -> String {
        guard let data = try? JSONEncoder().encode(presets) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(_ text: String?) -> [ExportPreset] {
        guard let text, let data = text.data(using: .utf8),
              let list = try? JSONDecoder().decode([ExportPreset].self, from: data) else { return [] }
        return list
    }
}
