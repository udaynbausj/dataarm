import AppKit
import DataArmCore

/// How a cell should be tinted. The owner tracks pending edits; the grid only shows them.
enum GridCellState: Equatable, Sendable {
    case normal
    /// The value was changed but not saved yet.
    case edited
    /// The whole row is new and not saved yet.
    case insertedRow
    /// The whole row will be deleted when edits are saved.
    case deletedRow
    /// A cell of a new row the user has not filled in, e.g. "DEFAULT" or "auto". Drawn dim and italic on the
    /// new-row tint. It is not a value: editing starts empty, and the owner's `gridCell` decides what Copy gets.
    case placeholder(String)
}

/// Where the grid's rows come from. The grid asks only for what it is about to draw.
/// `column` is always the index into `gridColumns`, whatever order the user dragged the columns into.
@MainActor
protocol GridDataSource: AnyObject {
    var gridColumns: [ResultColumn] { get }
    var gridRowCount: Int { get }
    func gridCell(row: Int, column: Int) -> CellValue
    func gridCellState(row: Int, column: Int) -> GridCellState
    func gridCanEdit(row: Int, column: Int) -> Bool
}

/// A rectangle of cells. `columns` are data-column indices, listed left to right as the user sees them.
struct GridRange: Equatable, Sendable {
    var rows: ClosedRange<Int>
    var columns: [Int]
    /// True when the user picked whole rows (gutter, ⌘A).
    var isWholeRows: Bool

    var rowIndexes: IndexSet { IndexSet(integersIn: rows) }
    var cellCount: Int { rows.count * columns.count }
}

/// What an owner handles from the column popover.
struct GridColumnFeatures: OptionSet, Sendable {
    let rawValue: Int
    /// Sort Ascending / Descending / Clear rows; the owner gets `requestSort`.
    static let sort = GridColumnFeatures(rawValue: 1)
    /// The filter editor; the owner gets `applyFilter` / `clearFilterForColumn`.
    static let filter = GridColumnFeatures(rawValue: 2)
    /// The "Top values" list (needs `.filter`); the owner gets `topValuesFor`.
    static let topValues = GridColumnFeatures(rawValue: 4)
}

/// Things the grid tells its owner. Every method has a default, so the owner implements only what it needs.
@MainActor
protocol GridViewDelegate: AnyObject {
    func gridSelectionDidChange(_ grid: GridView)
    /// The user clicked a column header. Sort the data, then call `setSort(column:ascending:)` and `reloadData()`.
    func grid(_ grid: GridView, didClickHeaderOf column: Int)
    /// An in-place edit finished with a new value. The grid does not change anything itself.
    func grid(_ grid: GridView, commitEdit value: CellValue, row: Int, column: Int)
    /// "Set NULL" on the selection. The owner decides which of these cells may change.
    func grid(_ grid: GridView, setNullIn range: GridRange)
    func grid(_ grid: GridView, deleteRows rows: IndexSet)
    func grid(_ grid: GridView, filterByValueAt row: Int, column: Int)
    /// Return true if the owner put something on the pasteboard. Return false to get the default TSV copy.
    func grid(_ grid: GridView, copy range: GridRange) -> Bool
    /// Names for the "Copy as" submenu, e.g. ["CSV", "JSON", "SQL INSERT"]. Empty hides the submenu.
    func gridCopyFormats(_ grid: GridView) -> [String]
    func grid(_ grid: GridView, copy range: GridRange, as format: String)
    /// Last chance to add or remove context-menu items. `cell` is nil when the click was not on a cell.
    func grid(_ grid: GridView, willShowMenu menu: NSMenu, forRow row: Int?, column: Int?)
    /// A column was resized, moved, hidden or shown. Read `columnWidths`, `columnOrder`, `hiddenColumns`.
    func gridColumnLayoutDidChange(_ grid: GridView)

    // Column sort and filter, from the header button and the column popover.
    // The grid draws the state and owns the popover; the owner decides what a sort or filter means.

    /// What the column popover offers. The default, none, leaves only the column chores.
    func gridColumnFeatures(_ grid: GridView) -> GridColumnFeatures
    /// The filter in force on `column`, or nil. Drives the header indicator and fills the popover.
    func grid(_ grid: GridView, filterFor column: Int) -> GridColumnFilter?
    func grid(_ grid: GridView, applyFilter filter: GridColumnFilter, forColumn column: Int)
    func grid(_ grid: GridView, clearFilterForColumn column: Int)
    /// Sort from the popover: `ascending` nil means clear. `additive` adds to the sorts already in force.
    func grid(_ grid: GridView, requestSort ascending: Bool?, column: Int, additive: Bool)
    /// ⌘V (or "Paste as New Rows" from the menu). The owner reads the pasteboard and the selection.
    func gridPaste(_ grid: GridView, asNewRows: Bool)
    /// ⌘D: copy the selected rows as new rows.
    func gridDuplicateRows(_ grid: GridView)
    /// ⌥⌘Z: put the selected cells back to their loaded values.
    func gridRevertCells(_ grid: GridView)
    /// Whether the paste / clone / revert items are offered (an editable grid).
    func gridAcceptsPaste(_ grid: GridView) -> Bool
    /// The most frequent values of `column`, at most 12, with counts. Called when the popover opens and cancelled
    /// (Swift task cancellation) when it closes. Return nil to show nothing. The grid gives up after 1.5 s.
    func grid(_ grid: GridView, topValuesFor column: Int) async -> [GridTopValue]?
}

extension GridViewDelegate {
    func gridSelectionDidChange(_ grid: GridView) {}
    func grid(_ grid: GridView, didClickHeaderOf column: Int) {}
    func grid(_ grid: GridView, commitEdit value: CellValue, row: Int, column: Int) {}
    func grid(_ grid: GridView, setNullIn range: GridRange) {}
    func grid(_ grid: GridView, deleteRows rows: IndexSet) {}
    func grid(_ grid: GridView, filterByValueAt row: Int, column: Int) {}
    func grid(_ grid: GridView, copy range: GridRange) -> Bool { false }
    func gridCopyFormats(_ grid: GridView) -> [String] { [] }
    func grid(_ grid: GridView, copy range: GridRange, as format: String) {}
    func grid(_ grid: GridView, willShowMenu menu: NSMenu, forRow row: Int?, column: Int?) {}
    func gridColumnLayoutDidChange(_ grid: GridView) {}
    func gridColumnFeatures(_ grid: GridView) -> GridColumnFeatures { [] }
    func gridPaste(_ grid: GridView, asNewRows: Bool) { NSSound.beep() }
    func gridDuplicateRows(_ grid: GridView) { NSSound.beep() }
    func gridRevertCells(_ grid: GridView) { NSSound.beep() }
    func gridAcceptsPaste(_ grid: GridView) -> Bool { false }
    func grid(_ grid: GridView, filterFor column: Int) -> GridColumnFilter? { nil }
    func grid(_ grid: GridView, applyFilter filter: GridColumnFilter, forColumn column: Int) {}
    func grid(_ grid: GridView, clearFilterForColumn column: Int) {}
    func grid(_ grid: GridView, requestSort ascending: Bool?, column: Int, additive: Bool) {}
    func grid(_ grid: GridView, topValuesFor column: Int) async -> [GridTopValue]? { nil }
}

/// The selection, in display coordinates: rows are row indices, columns are positions on screen
/// (0 = leftmost visible column after any reordering). The grid converts to data columns at its edge.
struct GridSelection: Equatable {
    /// The cell with the focus ring. Keys act on it.
    var focusRow: Int
    var focusColumn: Int
    /// The other corner of the rectangle. Equal to the focus for a single cell.
    var anchorRow: Int
    var anchorColumn: Int
    var isWholeRows: Bool

    static let none = GridSelection(focusRow: -1, focusColumn: -1, anchorRow: -1, anchorColumn: -1, isWholeRows: false)

    var isEmpty: Bool { focusRow < 0 }
    var rowRange: ClosedRange<Int> { min(focusRow, anchorRow)...max(focusRow, anchorRow) }
    var columnRange: ClosedRange<Int> { min(focusColumn, anchorColumn)...max(focusColumn, anchorColumn) }
    var isSingleCell: Bool { focusRow == anchorRow && focusColumn == anchorColumn && !isWholeRows }

    func contains(row: Int) -> Bool { !isEmpty && rowRange.contains(row) }
    func contains(row: Int, column: Int) -> Bool {
        !isEmpty && rowRange.contains(row) && columnRange.contains(column)
    }

    static func cell(_ row: Int, _ column: Int) -> GridSelection {
        GridSelection(focusRow: row, focusColumn: column, anchorRow: row, anchorColumn: column, isWholeRows: false)
    }
}
