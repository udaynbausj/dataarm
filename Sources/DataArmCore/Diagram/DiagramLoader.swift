import Foundation

extension DiagramModel {
    /// Reads a whole database for the diagram: the table list and three `information_schema` queries
    /// (columns, indexes, foreign keys), however many tables there are. Runs on the session's control connection.
    /// `progress` gets the number of tables once they are known.
    public static func load(session: Session, database: String,
                            progress: (@Sendable (Int) -> Void)? = nil) async throws -> DiagramModel {
        let db = SQLQuote.string(database)
        let tables = try await session.schema.tables(in: database)
        progress?(tables.count)
        if tables.isEmpty { return DiagramModel(database: database, tables: [], relations: []) }

        let columnRows = try await session.runOnControl("""
            SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_COMMENT
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(db)
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """).rows.map {
            DiagramColumnRow(table: $0.text(0), column: $0.text(1), type: $0.text(2), nullable: $0.text(3) == "YES",
                             comment: $0.text(4))
        }
        let indexRows = try await session.runOnControl("""
            SELECT TABLE_NAME, COLUMN_NAME, INDEX_NAME
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = \(db) AND COLUMN_NAME IS NOT NULL
            """).rows.map {
            DiagramIndexRow(table: $0.text(0), column: $0.text(1), isPrimary: $0.text(2) == "PRIMARY")
        }
        let fkRows = try await session.runOnControl("""
            SELECT k.CONSTRAINT_NAME, k.TABLE_NAME, k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME,
                   k.REFERENCED_COLUMN_NAME, r.DELETE_RULE, r.UPDATE_RULE
            FROM information_schema.KEY_COLUMN_USAGE k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS r
              ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
             AND r.TABLE_NAME = k.TABLE_NAME
            WHERE k.TABLE_SCHEMA = \(db) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """).rows.map {
            DiagramForeignKeyRow(constraint: $0.text(0), table: $0.text(1), column: $0.text(2), referencedSchema: $0.text(3),
                                 referencedTable: $0.text(4), referencedColumn: $0.text(5), onDelete: $0.text(6),
                                 onUpdate: $0.text(7))
        }
        return assemble(database: database, tables: tables, columns: columnRows, indexes: indexRows, foreignKeys: fkRows)
    }
}

fileprivate extension Array where Element == CellValue {
    /// information_schema text can arrive as bytes; NULL becomes empty.
    func text(_ i: Int) -> String {
        guard i < count else { return "" }
        switch self[i] {
        case .null: return ""
        case .text(let s): return s
        case .bytes(let d): return String(decoding: d, as: UTF8.self)
        }
    }
}
