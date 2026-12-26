import Foundation
import DataArmCore

/// Where pasted cells go, as in DataGrip. Works on pending edits only; nothing is sent until Submit.
///
/// - One value into a selection of many cells: every selected cell gets it.
/// - A block: starts at the focused cell, fills right and down, stops at the last column; rows past the
///   loaded ones become new rows.
/// - As new rows (the menu item, or whole rows picked in the gutter): one new row per pasted row.
/// A header row that names the columns maps by name instead of by position.
enum TablePaste {
    struct Summary: Equatable {
        var cells = 0
        var newRows = 0
        /// Cells that could not take a value: read-only columns, deleted rows, past the last column.
        var skipped = 0
        /// Values that do not look like their column's type (a word in a number column). Sent anyway.
        var doubtful = 0

        var statusText: String {
            var parts = ["Pasted \(cells.formatted()) \(cells == 1 ? "cell" : "cells")"]
            if newRows > 0 { parts.append("\(newRows) new \(newRows == 1 ? "row" : "rows")") }
            if skipped > 0 { parts.append("\(skipped) skipped (read-only or out of range)") }
            if doubtful > 0 { parts.append("\(doubtful) may not fit the column type") }
            return parts.joined(separator: " · ")
        }
    }

    struct Target {
        var columns: [ResultColumn]
        /// Data-column indices left to right as shown.
        var displayOrder: [Int]
        var loadedRows: Int
        var focusRow: Int
        var focusDisplayColumn: Int
        var selection: GridRange?
    }

    static func apply(_ table: ClipboardParser.Table, to edits: inout PendingEdits, target: Target, asNewRows: Bool) -> Summary {
        var summary = Summary()
        guard !table.rows.isEmpty else { return summary }
        let byName: [Int]? = table.header.map { names in
            names.map { name in target.columns.firstIndex { $0.name.lowercased() == name.lowercased() } ?? -1 }
        }

        func value(_ text: String, column: Int) -> CellValue {
            let col = target.columns[column]
            if col.isNullable, ClipboardParser.isNullLiteral(text) { return .null }
            if !text.isEmpty, looksWrong(text, kind: col.kind) { summary.doubtful += 1 }
            return .text(text)
        }

        func set(_ text: String, row: Int, column: Int, in all: inout PendingEdits) {
            guard all.canEditCell(column: column) else { summary.skipped += 1; return }
            let v = value(text, column: column)
            let ok = row < target.loadedRows
                ? all.setValue(v, row: row, column: column)
                : all.setInsertedValue(v, insertedRow: row - target.loadedRows, column: column)
            if ok { summary.cells += 1 } else { summary.skipped += 1 }
        }

        edits.group { all in
            // One value into many selected cells.
            if table.rows.count == 1, table.rows[0].count == 1, let range = target.selection, range.cellCount > 1, !asNewRows {
                for row in range.rows {
                    for column in range.columns { set(table.rows[0][0], row: row, column: column, in: &all) }
                }
                return
            }

            let newRows = asNewRows || target.selection?.isWholeRows == true
            for (i, cells) in table.rows.enumerated() {
                let row: Int
                if newRows {
                    guard let added = all.addRow() else { summary.skipped += cells.count; continue }
                    row = target.loadedRows + added
                    summary.newRows += 1
                } else {
                    row = target.focusRow + i
                    if row >= target.loadedRows + all.insertedRowCount {
                        guard all.addRow() != nil else { summary.skipped += cells.count; continue }
                        summary.newRows += 1
                    }
                }
                for (j, text) in cells.enumerated() {
                    let column: Int
                    if let byName {
                        guard j < byName.count, byName[j] >= 0 else { summary.skipped += 1; continue }
                        column = byName[j]
                    } else {
                        let display = (newRows ? 0 : target.focusDisplayColumn) + j
                        guard display < target.displayOrder.count else { summary.skipped += 1; continue }
                        column = target.displayOrder[display]
                    }
                    // New rows leave auto-increment columns to the server unless a value was given.
                    if row >= target.loadedRows, target.columns[column].isAutoIncrement, text.isEmpty { continue }
                    set(text, row: row, column: column, in: &all)
                }
            }
        }
        return summary
    }

    /// A word in a number column or something that is not a date in a date column. The server decides; this only warns.
    static func looksWrong(_ text: String, kind: ColumnKind) -> Bool {
        if ClipboardParser.isNullLiteral(text) { return false }
        switch kind {
        case .integer, .decimal, .float, .year: return Double(text.trimmingCharacters(in: .whitespaces)) == nil
        case .date, .datetime: return text.first.map { !$0.isNumber } ?? false
        default: return false
        }
    }
}
