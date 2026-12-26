import Foundation

/// One value in a result. MySQL's text protocol sends everything as text, so we keep it as text
/// and never parse it into numbers or dates. That keeps big results cheap and shows exactly
/// what the server sent.
public enum CellValue: Hashable, Sendable {
    case null
    case text(String)
    /// Used for binary columns (BLOB, BINARY, BIT, geometry) and for text that is not valid UTF-8.
    case bytes(Data)
}

/// What kind of value a column holds. Drives alignment, the editor used, and how exports quote it.
public enum ColumnKind: String, Sendable, Codable {
    case integer, decimal, float, bit, boolean
    case text, json, enumeration, set
    case date, time, datetime, year
    case binary, geometry
    case other
}

/// One column of a result.
public struct ResultColumn: Hashable, Sendable {
    /// Name as the query returned it (the alias if there is one).
    public var name: String
    /// Real table and column behind it. Empty for expressions like `COUNT(*)`.
    public var sourceDatabase: String
    public var sourceTable: String
    public var sourceColumn: String
    /// Type as MySQL prints it, e.g. `BIGINT UNSIGNED`, `VARCHAR`, `DATETIME`.
    public var typeName: String
    public var kind: ColumnKind
    public var isPrimaryKey: Bool
    public var isNullable: Bool
    public var isAutoIncrement: Bool

    public init(
        name: String,
        sourceDatabase: String = "",
        sourceTable: String = "",
        sourceColumn: String = "",
        typeName: String,
        kind: ColumnKind,
        isPrimaryKey: Bool = false,
        isNullable: Bool = true,
        isAutoIncrement: Bool = false
    ) {
        self.name = name
        self.sourceDatabase = sourceDatabase
        self.sourceTable = sourceTable
        self.sourceColumn = sourceColumn
        self.typeName = typeName
        self.kind = kind
        self.isPrimaryKey = isPrimaryKey
        self.isNullable = isNullable
        self.isAutoIncrement = isAutoIncrement
    }
}

public typealias Row = [CellValue]

/// The outcome of one SQL statement.
public struct StatementResult: Sendable {
    public var sql: String
    /// Empty for statements that return no rows (INSERT, UPDATE, DDL).
    public var columns: [ResultColumn]
    public var rows: [Row]
    public var affectedRows: UInt64
    public var lastInsertID: UInt64?
    public var warningCount: Int
    public var duration: Duration
    /// From sending the statement to the first byte of the server's answer.
    /// This is the server working (plus one network round trip). `nil` if not measured.
    public var executionTime: Duration?
    /// From the first byte of the answer to the last row. This is rows travelling over the
    /// network and being decoded. `nil` if not measured; near zero for statements without rows.
    public var fetchTime: Duration?
    /// Bytes of the answer read from the socket. `nil` if not measured.
    public var bytesReceived: UInt64?
    /// True when we stopped reading at the row limit and the server had more.
    public var hitRowLimit: Bool

    public var returnsRows: Bool { !columns.isEmpty }

    public init(
        sql: String,
        columns: [ResultColumn] = [],
        rows: [Row] = [],
        affectedRows: UInt64 = 0,
        lastInsertID: UInt64? = nil,
        warningCount: Int = 0,
        duration: Duration = .zero,
        hitRowLimit: Bool = false
    ) {
        self.sql = sql
        self.columns = columns
        self.rows = rows
        self.affectedRows = affectedRows
        self.lastInsertID = lastInsertID
        self.warningCount = warningCount
        self.duration = duration
        self.hitRowLimit = hitRowLimit
    }
}

/// Errors the UI shows to the user. `message` is already fit to display.
public enum DataArmError: Error, Sendable, Equatable {
    /// The server rejected the statement. `code` is the MySQL error number, e.g. 1064.
    case server(code: Int, sqlState: String, message: String)
    case connectionFailed(String)
    case authenticationFailed(String)
    case tunnelFailed(String)
    case connectionLost(String)
    /// The user cancelled. Not shown as an error.
    case cancelled
    /// Blocked on our side because the connection is read-only.
    case blockedReadOnly(statement: String)
    case io(String)
    case invalid(String)
}
