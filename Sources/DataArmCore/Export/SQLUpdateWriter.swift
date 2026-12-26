import Foundation

public struct SQLUpdateOptions: Sendable {
    public var database: String
    public var table: String
    /// The columns of the WHERE clause. They are not in the SET list.
    public var keyColumns: [String]

    public init(database: String = "", table: String, keyColumns: [String]) {
        self.database = database
        self.table = table
        self.keyColumns = keyColumns
    }
}

/// Writes one `UPDATE t SET a = 1, b = 'x' WHERE id = 7;` per row.
/// A NULL key is written `IS NULL`, because `= NULL` never matches.
public final class SQLUpdateWriter: ExportWriter {
    private let out: BufferedOutput
    private let options: SQLUpdateOptions
    private var kinds: [ColumnKind] = []
    private var names: [String] = []
    private var keyIndexes: [Int] = []
    private var setIndexes: [Int] = []
    private var prefix = ""

    public init(sink: ExportSink, options: SQLUpdateOptions) {
        out = BufferedOutput(sink: sink)
        self.options = options
    }

    public func begin(columns: [ResultColumn]) throws {
        guard !options.keyColumns.isEmpty else {
            throw DataArmError.invalid("SQL UPDATE needs key columns to put in the WHERE clause. "
                + "This table has no primary key, so pick the columns that identify a row.")
        }
        names = columns.map(\.name)
        kinds = columns.map(\.kind)
        keyIndexes = []
        for key in options.keyColumns {
            guard let i = names.firstIndex(of: key) else {
                throw DataArmError.invalid("The key column \(key) must be one of the exported columns.")
            }
            keyIndexes.append(i)
        }
        setIndexes = names.indices.filter { !keyIndexes.contains($0) }
        guard !setIndexes.isEmpty else {
            throw DataArmError.invalid("Every exported column is a key column, so there is nothing to SET. Include at least one more column.")
        }
        prefix = "UPDATE " + SQLQuote.qualified(database: options.database, table: options.table) + " SET "
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            var line = prefix
            for (n, i) in setIndexes.enumerated() {
                if n > 0 { line += ", " }
                line += SQLQuote.identifier(names[i]) + " = " + SQLQuote.literal(row[i], kind: kinds[i])
            }
            line += " WHERE "
            for (n, i) in keyIndexes.enumerated() {
                if n > 0 { line += " AND " }
                line += SQLQuote.identifier(names[i])
                if case .null = row[i] { line += " IS NULL" } else { line += " = " + SQLQuote.literal(row[i], kind: kinds[i]) }
            }
            line += ";\n"
            try out.append(line)
        }
    }

    public func finish() throws { try out.finish() }
}
