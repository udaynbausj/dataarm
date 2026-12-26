import Foundation

public struct SQLExportOptions: Sendable {
    public var database: String
    public var table: String
    public var rowsPerStatement: Int
    /// Written first, e.g. the output of `SHOW CREATE TABLE`. A closing `;` is added if missing.
    public var createTableSQL: String?
    public var verb: SQLInsertVerb
    /// Off writes `INSERT INTO t VALUES (…)`, which relies on the column order of the table.
    public var includeColumnList: Bool

    public init(database: String = "", table: String, rowsPerStatement: Int = 500, createTableSQL: String? = nil,
                verb: SQLInsertVerb = .insert, includeColumnList: Bool = true) {
        self.database = database
        self.table = table
        self.rowsPerStatement = rowsPerStatement
        self.createTableSQL = createTableSQL
        self.verb = verb
        self.includeColumnList = includeColumnList
    }
}

/// Writes `INSERT INTO `t` (`a`,`b`) VALUES (…),(…);` with several rows per statement.
public final class SQLInsertWriter: ExportWriter {
    private let out: BufferedOutput
    private let options: SQLExportOptions
    private var head = ""
    private var kinds: [ColumnKind] = []
    private var inStatement = 0

    public init(sink: ExportSink, options: SQLExportOptions) {
        out = BufferedOutput(sink: sink)
        self.options = options
    }

    public func begin(columns: [ResultColumn]) throws {
        kinds = columns.map(\.kind)
        let table = SQLQuote.qualified(database: options.database, table: options.table)
        let list = options.includeColumnList
            ? " (" + columns.map { SQLQuote.identifier($0.name) }.joined(separator: ",") + ")" : ""
        head = "\(options.verb.keyword) \(table)\(list) VALUES"
        if var create = options.createTableSQL?.trimmingCharacters(in: .whitespacesAndNewlines), !create.isEmpty {
            if !create.hasSuffix(";") { create += ";" }
            try out.append(create + "\n\n")
        }
    }

    public func write(rows: [Row]) throws {
        let per = max(options.rowsPerStatement, 1)
        for row in rows {
            if inStatement == 0 {
                try out.append(head + "\n(")
            } else {
                try out.append(",\n(")
            }
            for i in 0..<row.count {
                if i > 0 { try out.append(",") }
                try out.append(SQLQuote.literal(row[i], kind: i < kinds.count ? kinds[i] : .other))
            }
            try out.append(")")
            inStatement += 1
            if inStatement == per {
                try out.append(";\n")
                inStatement = 0
            }
        }
    }

    public func finish() throws {
        if inStatement > 0 { try out.append(";\n") }
        try out.finish()
    }
}
