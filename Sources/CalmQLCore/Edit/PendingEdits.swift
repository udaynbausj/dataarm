import Foundation

/// One statement produced from the pending changes.
public struct EditStatement: Hashable, Sendable {
    public enum Kind: String, Sendable { case update, insert, delete }
    public var kind: Kind
    /// Ready to send. No closing `;`.
    public var sql: String
    /// One line a person can read, e.g. `Update orders where id = 5: status 'new' → 'paid'`.
    public var preview: String
    /// Index of the original row for update and delete; the position among new rows for insert.
    public var rowIndex: Int
    /// For update and delete: a SELECT that finds the same row by its original key. Used to tell "nothing
    /// to change" (MySQL reports 0 changed rows when the stored value is already equal) from "row is gone".
    public var existsSQL: String? = nil
}

/// Collects grid changes for one table and turns them into SQL.
///
/// Rows are identified by their position in `rows` (the page the grid shows). Columns are positions in
/// `columnNames`, which must match the order of the cells in each row.
public struct PendingEdits: Sendable {
    public let structure: TableStructure
    public let columnNames: [String]
    public let rows: [Row]

    private struct State: Sendable {
        var updates: [Int: [Int: CellValue]] = [:]      // row -> column -> new value
        var inserted: [[Int: CellValue]] = []           // each new row: column -> value
        var deleted: Set<Int> = []
    }
    private var state = State()
    private var history: [State] = []
    private var redoStack: [State] = []

    /// - Parameters:
    ///   - columnNames: the result column names in cell order. Defaults to the table's own column order
    ///     (right for `SELECT *`).
    public init(structure: TableStructure, rows: [Row], columnNames: [String]? = nil) {
        self.structure = structure
        self.rows = rows
        self.columnNames = columnNames ?? structure.columns.sorted { $0.position < $1.position }.map(\.name)
    }

    // MARK: Can we edit at all

    public var canEdit: Bool { readOnlyReason == nil }

    /// Why the table is shown read-only, or `nil` when it can be edited.
    public var readOnlyReason: String? {
        let t = structure.table
        if t.kind == .view { return "`\(t.name)` is a view. Views are read-only here." }
        if structure.primaryKey.isEmpty {
            return "`\(t.name)` has no primary key, so rows cannot be told apart. It is shown read-only."
        }
        let missing = structure.primaryKey.filter { !columnNames.contains($0) }
        if !missing.isEmpty {
            return "The result does not include the primary key column \(missing.map { "`\($0)`" }.joined(separator: ", ")), so rows cannot be told apart."
        }
        return nil
    }

    /// False for generated columns and when the table is read-only.
    public func canEditCell(column: Int) -> Bool {
        guard canEdit, columnNames.indices.contains(column), let def = definition(of: column) else { return false }
        return !def.extra.uppercased().contains("GENERATED")
    }

    // MARK: Counts for the badge

    public var updatedRowCount: Int { state.updates.count }
    public var insertedRowCount: Int { state.inserted.count }
    public var deletedRowCount: Int { state.deleted.count }
    public var totalCount: Int { updatedRowCount + insertedRowCount + deletedRowCount }
    public var hasChanges: Bool { totalCount > 0 }
    public var canUndo: Bool { !history.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    // MARK: Reading the current state (for drawing cells)

    /// The value to show: the pending one if there is one, otherwise the original.
    public func value(row: Int, column: Int) -> CellValue? {
        guard rows.indices.contains(row), columnNames.indices.contains(column), rows[row].indices.contains(column) else { return nil }
        return state.updates[row]?[column] ?? rows[row][column]
    }

    public func isCellChanged(row: Int, column: Int) -> Bool { state.updates[row]?[column] != nil }
    public func isRowDeleted(_ row: Int) -> Bool { state.deleted.contains(row) }

    /// The value of a cell in a new row, or `nil` if the user has not set it (the server default applies).
    public func insertedValue(insertedRow: Int, column: Int) -> CellValue? {
        guard state.inserted.indices.contains(insertedRow) else { return nil }
        return state.inserted[insertedRow][column]
    }

    // MARK: Changing

    /// Sets a cell. Setting it back to the original value removes the change.
    /// Returns false when the cell cannot be edited.
    @discardableResult
    public mutating func setValue(_ value: CellValue, row: Int, column: Int) -> Bool {
        guard canEditCell(column: column), rows.indices.contains(row), rows[row].indices.contains(column),
              !state.deleted.contains(row) else { return false }
        var next = state
        if rows[row][column] == value {
            next.updates[row]?[column] = nil
            if next.updates[row]?.isEmpty == true { next.updates[row] = nil }
        } else {
            next.updates[row, default: [:]][column] = value
        }
        commit(next)
        return true
    }

    /// Marks a row for deletion. Pending edits of that row are dropped.
    @discardableResult
    public mutating func deleteRow(_ row: Int) -> Bool {
        guard canEdit, rows.indices.contains(row), !state.deleted.contains(row) else { return false }
        var next = state
        next.deleted.insert(row)
        next.updates[row] = nil
        commit(next)
        return true
    }

    public mutating func undeleteRow(_ row: Int) {
        guard state.deleted.contains(row) else { return }
        var next = state
        next.deleted.remove(row)
        commit(next)
    }

    /// Adds an empty new row. Returns its position among the new rows.
    @discardableResult
    public mutating func addRow() -> Int? {
        guard canEdit else { return nil }
        var next = state
        next.inserted.append([:])
        commit(next)
        return next.inserted.count - 1
    }

    /// Sets a cell in a new row. `nil` unsets it so the server default applies.
    @discardableResult
    public mutating func setInsertedValue(_ value: CellValue?, insertedRow: Int, column: Int) -> Bool {
        guard canEditCell(column: column), state.inserted.indices.contains(insertedRow) else { return false }
        var next = state
        next.inserted[insertedRow][column] = value
        commit(next)
        return true
    }

    public mutating func removeInsertedRow(_ insertedRow: Int) {
        guard state.inserted.indices.contains(insertedRow) else { return }
        var next = state
        next.inserted.remove(at: insertedRow)
        commit(next)
    }

    /// Takes back the last change. Returns false if there is nothing to undo.
    @discardableResult
    public mutating func undo() -> Bool {
        guard let last = history.popLast() else { return false }
        redoStack.append(state)
        state = last
        return true
    }

    /// Puts back the change that `undo()` took away.
    @discardableResult
    public mutating func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        history.append(state)
        state = next
        return true
    }

    /// Runs `body` and makes everything it changed one undo step (deleting five rows is one ⌘Z).
    public mutating func group(_ body: (inout PendingEdits) -> Void) {
        let before = state
        let depth = history.count
        body(&self)
        guard history.count > depth else { return }
        history.removeSubrange(depth...)
        history.append(before)
    }

    public mutating func discardAll() {
        state = State()
        history.removeAll()
        redoStack.removeAll()
    }

    private mutating func commit(_ next: State) {
        history.append(state)
        redoStack.removeAll()
        state = next
    }

    // MARK: SQL

    /// Statements in the order to run them: deletes first (they free keys), then updates, then inserts.
    /// Empty when the table is read-only.
    public func statements() -> [EditStatement] {
        guard canEdit else { return [] }
        let table = SQLQuote.qualified(database: structure.table.database, table: structure.table.name)
        let tableName = structure.table.name
        var out: [EditStatement] = []

        for row in state.deleted.sorted() {
            let (whereSQL, whereText) = whereClause(row: row)
            out.append(EditStatement(kind: .delete,
                                     sql: "DELETE FROM \(table) WHERE \(whereSQL) LIMIT 1",
                                     preview: "Delete from \(tableName) where \(whereText)",
                                     rowIndex: row,
                                     existsSQL: "SELECT 1 FROM \(table) WHERE \(whereSQL) LIMIT 1"))
        }

        for row in state.updates.keys.sorted() {
            guard let changes = state.updates[row], !changes.isEmpty else { continue }
            let cols = changes.keys.sorted()
            let set = cols.map { "\(SQLQuote.identifier(columnNames[$0])) = \(literal(changes[$0]!, column: $0))" }
            let (whereSQL, whereText) = whereClause(row: row)
            let diff = cols.map { "\(columnNames[$0]) \(display(rows[row][$0])) → \(display(changes[$0]!))" }
            out.append(EditStatement(kind: .update,
                                     sql: "UPDATE \(table) SET \(set.joined(separator: ", ")) WHERE \(whereSQL) LIMIT 1",
                                     preview: "Update \(tableName) where \(whereText): \(diff.joined(separator: "; "))",
                                     rowIndex: row,
                                     existsSQL: "SELECT 1 FROM \(table) WHERE \(whereSQL) LIMIT 1"))
        }

        for (i, values) in state.inserted.enumerated() {
            let cols = values.keys.sorted()
            let names = cols.map { SQLQuote.identifier(columnNames[$0]) }.joined(separator: ", ")
            let vals = cols.map { literal(values[$0]!, column: $0) }.joined(separator: ", ")
            let shown = cols.map { "\(columnNames[$0]) = \(display(values[$0]!))" }
            out.append(EditStatement(kind: .insert,
                                     sql: "INSERT INTO \(table) (\(names)) VALUES (\(vals))",
                                     preview: "Insert into \(tableName)" + (shown.isEmpty ? " with default values" : ": " + shown.joined(separator: ", ")),
                                     rowIndex: i))
        }
        return out
    }

    /// All statements, one per line group, for a preview sheet.
    public var previewText: String { statements().map(\.preview).joined(separator: "\n") }

    /// All statements as a script, each ending with `;`.
    public var script: String { statements().map { $0.sql + ";" }.joined(separator: "\n") }

    // MARK: Helpers

    private func definition(of column: Int) -> ColumnDefinition? {
        let name = columnNames[column]
        return structure.columns.first { $0.name == name }
    }

    private func kind(of column: Int) -> ColumnKind { definition(of: column)?.kind ?? .other }

    private func literal(_ v: CellValue, column: Int) -> String { SQLQuote.literal(v, kind: kind(of: column)) }

    /// The row is found by its ORIGINAL primary key values, even if the user edited them.
    private func whereClause(row: Int) -> (sql: String, text: String) {
        var sql: [String] = []
        var text: [String] = []
        for key in structure.primaryKey {
            guard let col = columnNames.firstIndex(of: key) else { continue }
            let original = rows[row][col]
            let id = SQLQuote.identifier(key)
            if original == .null {
                sql.append("\(id) IS NULL")
                text.append("\(key) IS NULL")
            } else {
                sql.append("\(id) = \(literal(original, column: col))")
                text.append("\(key) = \(display(original))")
            }
        }
        return (sql.joined(separator: " AND "), text.joined(separator: " AND "))
    }

    private func display(_ v: CellValue) -> String {
        switch v {
        case .null: return "NULL"
        case .bytes(let d): return "<\(d.count) bytes>"
        case .text(let s):
            let oneLine = s.replacingOccurrences(of: "\n", with: "↵")
            let short = oneLine.count > 40 ? String(oneLine.prefix(40)) + "…" : oneLine
            return "'\(short)'"
        }
    }
}
