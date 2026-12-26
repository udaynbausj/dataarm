import Foundation

/// Things shown in the sidebar and the Structure tab. Filled from `information_schema`.

public enum TableKind: String, Sendable, Codable {
    case table, view
}

public struct TableSummary: Hashable, Sendable, Identifiable {
    public var database: String
    public var name: String
    public var kind: TableKind
    public var engine: String?
    /// InnoDB's estimate. Can be far off; only show it with a "~".
    public var estimatedRows: UInt64?
    public var dataBytes: UInt64?
    public var comment: String

    public var id: String { "\(database).\(name)" }

    public init(database: String, name: String, kind: TableKind, engine: String? = nil,
                estimatedRows: UInt64? = nil, dataBytes: UInt64? = nil, comment: String = "") {
        self.database = database
        self.name = name
        self.kind = kind
        self.engine = engine
        self.estimatedRows = estimatedRows
        self.dataBytes = dataBytes
        self.comment = comment
    }
}

public enum RoutineKind: String, Sendable, Codable {
    case procedure, function
}

public struct RoutineSummary: Hashable, Sendable, Identifiable {
    public var database: String
    public var name: String
    public var kind: RoutineKind
    public var id: String { "\(database).\(kind.rawValue).\(name)" }

    public init(database: String, name: String, kind: RoutineKind) {
        self.database = database
        self.name = name
        self.kind = kind
    }
}

public struct ColumnDefinition: Hashable, Sendable {
    public var name: String
    public var position: Int
    /// Full type as MySQL prints it, e.g. `bigint unsigned`, `varchar(255)`, `enum('a','b')`.
    public var columnType: String
    public var kind: ColumnKind
    public var isNullable: Bool
    /// `nil` means no default. The text `NULL` default is reported as `nil` with `isNullable` true.
    public var defaultValue: String?
    public var isPrimaryKey: Bool
    public var isAutoIncrement: Bool
    /// e.g. `on update CURRENT_TIMESTAMP`, `VIRTUAL GENERATED`.
    public var extra: String
    public var charset: String?
    public var collation: String?
    public var comment: String
    /// Allowed values, for ENUM and SET columns only.
    public var allowedValues: [String]

    public init(name: String, position: Int, columnType: String, kind: ColumnKind, isNullable: Bool,
                defaultValue: String? = nil, isPrimaryKey: Bool = false, isAutoIncrement: Bool = false,
                extra: String = "", charset: String? = nil, collation: String? = nil,
                comment: String = "", allowedValues: [String] = []) {
        self.name = name
        self.position = position
        self.columnType = columnType
        self.kind = kind
        self.isNullable = isNullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.isAutoIncrement = isAutoIncrement
        self.extra = extra
        self.charset = charset
        self.collation = collation
        self.comment = comment
        self.allowedValues = allowedValues
    }
}

public struct IndexDefinition: Hashable, Sendable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    public var isPrimary: Bool
    /// BTREE, HASH, FULLTEXT, SPATIAL.
    public var type: String

    public init(name: String, columns: [String], isUnique: Bool, isPrimary: Bool, type: String) {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
        self.isPrimary = isPrimary
        self.type = type
    }
}

public struct ForeignKeyDefinition: Hashable, Sendable {
    public var name: String
    public var columns: [String]
    public var referencedDatabase: String
    public var referencedTable: String
    public var referencedColumns: [String]
    public var onUpdate: String
    public var onDelete: String

    public init(name: String, columns: [String], referencedDatabase: String, referencedTable: String,
                referencedColumns: [String], onUpdate: String, onDelete: String) {
        self.name = name
        self.columns = columns
        self.referencedDatabase = referencedDatabase
        self.referencedTable = referencedTable
        self.referencedColumns = referencedColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
}

/// Everything the Structure tab shows for one table.
public struct TableStructure: Sendable {
    public var table: TableSummary
    public var columns: [ColumnDefinition]
    public var indexes: [IndexDefinition]
    public var foreignKeys: [ForeignKeyDefinition]
    /// Output of `SHOW CREATE TABLE` / `SHOW CREATE VIEW`.
    public var createStatement: String

    /// Primary key column names in key order. Empty means rows cannot be edited safely.
    public var primaryKey: [String] {
        indexes.first(where: \.isPrimary)?.columns ?? []
    }

    public init(table: TableSummary, columns: [ColumnDefinition], indexes: [IndexDefinition],
                foreignKeys: [ForeignKeyDefinition], createStatement: String) {
        self.table = table
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.createStatement = createStatement
    }
}
