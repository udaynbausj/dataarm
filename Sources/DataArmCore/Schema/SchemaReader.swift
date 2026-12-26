import Foundation

/// Reads databases, tables, routines and table structure from `information_schema`.
/// Runs on the session's control connection, so it never waits behind a tab's query.
public struct SchemaReader: Sendable {
    let session: Session

    init(session: Session) {
        self.session = session
    }

    public func databases() async throws -> [String] {
        try await rows("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA ORDER BY SCHEMA_NAME")
            .map { $0.string(0) }
    }

    public func tables(in database: String) async throws -> [TableSummary] {
        try await rows("""
            SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_ROWS, DATA_LENGTH, TABLE_COMMENT
            FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLQuote.string(database))
            ORDER BY TABLE_NAME
            """).map { Self.tableSummary(database: database, $0) }
    }

    public func routines(in database: String) async throws -> [RoutineSummary] {
        try await rows("""
            SELECT ROUTINE_NAME, ROUTINE_TYPE FROM information_schema.ROUTINES
            WHERE ROUTINE_SCHEMA = \(SQLQuote.string(database))
            ORDER BY ROUTINE_NAME, ROUTINE_TYPE
            """).map {
            RoutineSummary(database: database, name: $0.string(0),
                           kind: $0.string(1).uppercased() == "FUNCTION" ? .function : .procedure)
        }
    }

    /// Every table's column names in `database`, in column order, from one query. For autocomplete.
    public func columnNames(in database: String) async throws -> [String: [String]] {
        var out: [String: [String]] = [:]
        for row in try await rows("""
            SELECT TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = \(SQLQuote.string(database))
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """) {
            out[row.string(0), default: []].append(row.string(1))
        }
        return out
    }

    public func structure(database: String, table: String) async throws -> TableStructure {
        let db = SQLQuote.string(database)
        let tb = SQLQuote.string(table)

        let summaries = try await rows("""
            SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_ROWS, DATA_LENGTH, TABLE_COMMENT
            FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(db) AND TABLE_NAME = \(tb)
            """)
        guard let summaryRow = summaries.first else {
            throw DataArmError.invalid("Table \(database).\(table) does not exist.")
        }
        let summary = Self.tableSummary(database: database, summaryRow)

        let indexes = try await rows("""
            SELECT INDEX_NAME, NON_UNIQUE, COLUMN_NAME, INDEX_TYPE, EXPRESSION
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = \(db) AND TABLE_NAME = \(tb)
            ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME, SEQ_IN_INDEX
            """).reduce(into: [IndexDefinition]()) { list, row in
            let name = row.string(0)
            // A functional index part has no column, only an expression.
            let column = row.optionalString(2) ?? "(\(row.string(4)))"
            if let last = list.last, last.name == name {
                list[list.count - 1].columns.append(column)
            } else {
                list.append(IndexDefinition(name: name, columns: [column], isUnique: row.string(1) == "0",
                                            isPrimary: name == "PRIMARY", type: row.string(3)))
            }
        }
        let primaryColumns = Set(indexes.first(where: \.isPrimary)?.columns ?? [])

        let columns = try await rows("""
            SELECT COLUMN_NAME, ORDINAL_POSITION, COLUMN_TYPE, DATA_TYPE, IS_NULLABLE, COLUMN_DEFAULT,
                   EXTRA, CHARACTER_SET_NAME, COLLATION_NAME, COLUMN_COMMENT
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(db) AND TABLE_NAME = \(tb)
            ORDER BY ORDINAL_POSITION
            """).map { row -> ColumnDefinition in
            let name = row.string(0)
            let columnType = row.string(2)
            let rawExtra = row.string(6)
            // DEFAULT_GENERATED only marks an expression default; the default itself says that.
            let extra = rawExtra.replacingOccurrences(of: "DEFAULT_GENERATED", with: "")
                .trimmingCharacters(in: .whitespaces)
            return ColumnDefinition(
                name: name,
                position: Int(row.string(1)) ?? 0,
                columnType: columnType,
                kind: ColumnTypes.kind(dataType: row.string(3), columnType: columnType),
                isNullable: row.string(4) == "YES",
                defaultValue: row.optionalString(5),
                isPrimaryKey: primaryColumns.contains(name),
                isAutoIncrement: rawExtra.lowercased().contains("auto_increment"),
                extra: extra,
                charset: row.optionalString(7),
                collation: row.optionalString(8),
                comment: row.string(9),
                allowedValues: ColumnTypes.allowedValues(columnType: columnType)
            )
        }

        let foreignKeys = try await rows("""
            SELECT k.CONSTRAINT_NAME, k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME,
                   k.REFERENCED_COLUMN_NAME, r.UPDATE_RULE, r.DELETE_RULE
            FROM information_schema.KEY_COLUMN_USAGE k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS r
              ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
             AND r.TABLE_NAME = k.TABLE_NAME
            WHERE k.TABLE_SCHEMA = \(db) AND k.TABLE_NAME = \(tb) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """).reduce(into: [ForeignKeyDefinition]()) { list, row in
            let name = row.string(0)
            if let last = list.last, last.name == name {
                list[list.count - 1].columns.append(row.string(1))
                list[list.count - 1].referencedColumns.append(row.string(4))
            } else {
                list.append(ForeignKeyDefinition(name: name, columns: [row.string(1)], referencedDatabase: row.string(2),
                                                 referencedTable: row.string(3), referencedColumns: [row.string(4)],
                                                 onUpdate: row.string(5), onDelete: row.string(6)))
            }
        }

        // Works for views too; their second column is `Create View`.
        let create = try await rows("SHOW CREATE TABLE " + SQLQuote.qualified(database: database, table: table))
        let createStatement = create.first.map { $0.count > 1 ? $0.string(1) : "" } ?? ""

        return TableStructure(table: summary, columns: columns, indexes: indexes, foreignKeys: foreignKeys,
                              createStatement: createStatement)
    }

    // MARK: Helpers

    private func rows(_ sql: String) async throws -> [Row] {
        try await session.runOnControl(sql).rows
    }

    private static func tableSummary(database: String, _ row: Row) -> TableSummary {
        let type = row.string(1).uppercased()
        let isView = type.contains("VIEW")
        return TableSummary(
            database: database,
            name: row.string(0),
            kind: isView ? .view : .table,
            engine: row.optionalString(2),
            estimatedRows: isView ? nil : row.optionalString(3).flatMap { UInt64($0) },
            dataBytes: isView ? nil : row.optionalString(4).flatMap { UInt64($0) },
            // MySQL puts the word VIEW in a view's comment.
            comment: isView ? "" : row.string(5)
        )
    }
}

fileprivate extension Array where Element == CellValue {
    /// Text of column `i`; empty for NULL. information_schema text can arrive as bytes, so decode it.
    func string(_ i: Int) -> String {
        optionalString(i) ?? ""
    }

    func optionalString(_ i: Int) -> String? {
        guard i < count else { return nil }
        switch self[i] {
        case .null: return nil
        case .text(let s): return s
        case .bytes(let d): return String(decoding: d, as: UTF8.self)
        }
    }
}
