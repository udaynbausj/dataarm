import AppKit
import DataArmCore

/// `--selftest`: drives the grid with real key events and API calls and checks the results.
/// Keys go straight to the table, so the window never needs focus and nothing is taken from the person.
@MainActor
final class GridSelfTest {
    private let grid: GridView
    private let source: DemoSource
    private var failures: [String] = []
    private var passes = 0

    init(grid: GridView, source: DemoSource) {
        self.grid = grid
        self.source = source
    }

    func run() async -> Bool {
        source.load(.wide)
        grid.reloadData()
        grid.selectCell(row: 0, column: 0)

        await resizeChecks()
        if CommandLine.arguments.contains("--resize-only") { return finish() }

        // AppKit copies header cells (column drag, some drawing paths). A copy that is not
        // retained properly frees the column's strings twice and crashes on release.
        // The names must be long: short Swift strings are stored inline and are never freed.
        let longName = String(repeating: "a_rather_long_column_name_", count: 4)
        let longColumn = ResultColumn(name: longName, sourceDatabase: longName, sourceTable: longName,
                                      sourceColumn: longName, typeName: longName, kind: .text)
        let original = GridHeaderCell(column: longColumn)
        autoreleasepool {
            for _ in 0..<200 { _ = original.copy() }
        }
        check(original.column.name == longName && original.column.typeName == longName,
              "a header cell survives being copied and freed")

        // Arrows, Tab, Home/End, ⌘↓ / ⌘↑, Page Down.
        key(.downArrow); key(.downArrow); key(.rightArrow)
        expectFocus(2, 1, "arrows")
        key(.tab)
        expectFocus(2, 2, "tab moves right")
        key(.tab, [.shift], characters: "\u{19}") // a real Shift-Tab arrives as the back-tab character
        expectFocus(2, 1, "shift-tab moves left")
        key(.end)
        expectFocus(2, grid.columns.count - 1, "End goes to last column")
        key(.home)
        expectFocus(2, 0, "Home goes to first column")
        key(.downArrow, [.command])
        expectFocus(source.gridRowCount - 1, 0, "⌘↓ goes to last row")
        key(.upArrow, [.command])
        expectFocus(0, 0, "⌘↑ goes to first row")
        key(.pageDown)
        check(grid.selection.focusRow > 10, "Page Down moves a page (row \(grid.selection.focusRow))")
        key(.upArrow, [.command])

        // Shift-arrows grow a rectangle; the range reports data columns.
        key(.rightArrow, [.shift]); key(.rightArrow, [.shift]); key(.downArrow, [.shift])
        if let range = grid.selectedRange {
            check(range.rows == 0...1 && range.columns == [0, 1, 2], "shift-arrows select 2 × 3 (got \(range.rows) \(range.columns))")
        } else { check(false, "shift-arrows made no range") }
        key(.escape)
        check(grid.selection.isSingleCell, "Esc collapses to one cell")

        // Copy as TSV.
        grid.setSelection(GridSelection(focusRow: 1, focusColumn: 1, anchorRow: 0, anchorColumn: 0, isWholeRows: false),
                          scrollToFocus: false)
        grid.copySelection()
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        let expected = (0...1).map { row in
            (0...1).map { GridCopy.field(source.gridCell(row: row, column: $0)) }.joined(separator: "\t")
        }.joined(separator: "\n") + "\n"
        check(copied == expected, "copy writes TSV")

        // ⌘A selects everything.
        grid.table.selectAll(nil)
        if let range = grid.selectedRange {
            check(range.rows == 0...(source.gridRowCount - 1) && range.columns.count == grid.columns.count && range.isWholeRows,
                  "⌘A selects all rows and columns")
        }

        // Typing starts an edit with that character; Return commits; the delegate gets the value.
        grid.selectCell(row: 3, column: 6)
        key(nil, characters: "Z")
        check(grid.editor != nil, "typing starts editing")
        if let fieldEditor = grid.window?.firstResponder as? NSTextView {
            fieldEditor.insertText("oe", replacementRange: fieldEditor.selectedRange())
            fieldEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        check(grid.editor == nil, "Return ends editing")
        check(source.gridCell(row: 3, column: 6) == .text("Zoe"), "Return commits the typed value")
        check(source.gridCellState(row: 3, column: 6) == .edited, "committed cell shows as edited")

        // Esc cancels.
        grid.selectCell(row: 5, column: 6)
        let before = source.gridCell(row: 5, column: 6)
        key(.return)
        if let fieldEditor = grid.window?.firstResponder as? NSTextView {
            fieldEditor.insertText("changed", replacementRange: NSRange(location: 0, length: (fieldEditor.string as NSString).length))
            fieldEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        }
        check(grid.editor == nil && source.gridCell(row: 5, column: 6) == before, "Esc cancels the edit")

        // Tab while editing commits and moves right.
        grid.selectCell(row: 6, column: 6)
        key(.return)
        if let fieldEditor = grid.window?.firstResponder as? NSTextView {
            fieldEditor.insertText("tabbed", replacementRange: NSRange(location: 0, length: (fieldEditor.string as NSString).length))
            fieldEditor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        }
        check(source.gridCell(row: 6, column: 6) == .text("tabbed"), "Tab commits")
        expectFocus(6, 7, "Tab while editing moves right")

        // Binary cells never edit in place.
        grid.selectCell(row: 0, column: 12)
        check(!grid.beginEditing(initialText: nil), "binary cell does not edit in place")

        // Appending rows keeps scroll position and selection, and is cheap.
        grid.selectCell(row: 500, column: 3)
        grid.window?.displayIfNeeded()
        let scrollBefore = grid.scrollView.contentView.bounds.origin
        let selectionBefore = grid.selection
        let start = CACurrentMediaTime()
        source.appendRows(100_000)
        grid.rowsAppended(count: 100_000)
        let appendMs = (CACurrentMediaTime() - start) * 1000
        print(String(format: "rowsAppended(100,000): %.3f ms", appendMs))
        grid.window?.displayIfNeeded()
        check(grid.scrollView.contentView.bounds.origin == scrollBefore, "append keeps the scroll position")
        check(grid.selection == selectionBefore, "append keeps the selection")
        // About 1.2 ms on an idle machine (NSTableView retiling); the bound is loose because self-tests run beside parallel builds.
        check(appendMs < 40, String(format: "append of 100,000 rows took %.2f ms", appendMs))
        check(grid.table.numberOfRows == source.gridRowCount, "table sees the new rows")

        // Column widths round-trip by name; sort arrow.
        grid.columnWidths = ["email": 333]
        check(grid.width(ofColumn: 7) == 333, "set width by name")
        check(grid.columnWidths["email"] == 333, "read width by name")
        grid.setSort(column: 3, ascending: false)
        check(grid.sortColumn == 3 && !grid.sortAscending, "sort arrow state")

        // Fit-to-content measures header and visible rows, and is capped.
        let fitted = grid.tableView(grid.table, sizeToFitWidthOfColumn: 10)
        check(fitted <= Theme.Grid.maxFitWidth && fitted > 60, "fit width for long text is capped (\(fitted))")

        // Context menu: the standard items, plus the owner's copy formats.
        if let menu = grid.contextMenu(row: 2, displayColumn: 1) {
            let titles = menu.items.map(\.title)
            for wanted in ["Copy", "Copy As", "Copy Column Name", "View Value", "Set NULL", "Filter by This Value", "Delete Row"] {
                check(titles.contains(wanted), "context menu has \(wanted)")
            }
        } else { check(false, "context menu exists") }

        // Dragging a column keeps the focused cell on the same data column.
        grid.selectCell(row: 2, column: 0)
        grid.table.moveColumn(0, toColumn: 2)
        check(grid.columnOrder.prefix(3) == [1, 2, 0], "column order after a move (\(Array(grid.columnOrder.prefix(3))))")
        check(grid.focusedCell?.column == 0, "focus follows the moved column")
        grid.table.moveColumn(2, toColumn: 0)

        // Whole rows from the gutter, then delete asks the delegate.
        grid.selectRows(from: 2, to: 4)
        check(grid.selectedRange?.isWholeRows == true && grid.selectedRange?.rows == 2...4, "gutter selects whole rows")
        key(.delete)
        check(source.gridCellState(row: 3, column: 0) == .deletedRow, "⌫ on whole rows marks them deleted")

        // Value viewer opens without blocking on a 4 MB value.
        grid.selectCell(row: 1, column: 11)
        let viewerStart = CACurrentMediaTime()
        grid.showValueViewer()
        let viewerMs = (CACurrentMediaTime() - viewerStart) * 1000
        print(String(format: "value viewer on a 4 MB JSON value opened in %.1f ms", viewerMs))
        check(grid.valueViewer != nil, String(format: "value viewer opens (%.1f ms)", viewerMs))
        grid.valueViewer?.close()
        grid.selectCell(row: 4, column: 10)
        let secondStart = CACurrentMediaTime()
        grid.showValueViewer()
        print(String(format: "second open (5 MB plain text): %.1f ms", (CACurrentMediaTime() - secondStart) * 1000))
        grid.valueViewer?.close()

        await columnPopoverChecks()
        mouseChecks()
        robustnessChecks()

        // reloadData on a million rows.
        source.load(.tall)
        let reloadStart = CACurrentMediaTime()
        grid.reloadData()
        let reloadMs = (CACurrentMediaTime() - reloadStart) * 1000
        print(String(format: "reloadData, 1,000,000 rows: %.2f ms", reloadMs))
        check(reloadMs < 16, String(format: "reloadData on 1,000,000 rows: %.2f ms", reloadMs))
        return finish()
    }

    /// Counts opaque-ish pixels in the sort button area of a header drawn with the given sort state.
    private func sortInkPixels(_ ascending: Bool?) -> Int {
        let column = ResultColumn(name: "id", typeName: "INT", kind: .integer)
        let cell = GridHeaderCell(column: column)
        cell.sortAscending = ascending
        let frame = NSRect(x: 0, y: 0, width: 160, height: 24)
        let view = NSView(frame: frame)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 24, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gc = NSGraphicsContext(bitmapImageRep: rep) else { return -1 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        cell.draw(withFrame: frame, in: view)
        NSGraphicsContext.restoreGraphicsState()
        let area = GridHeaderCell.sortRect(in: frame)
        var count = 0
        guard let base = rep.colorAt(x: Int(area.minX), y: Int(area.minY))?.usingColorSpace(.deviceRGB) else { return -1 }
        for y in Int(area.minY)..<Int(area.maxY) {
            for x in Int(area.minX)..<Int(area.maxX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let d = abs(c.redComponent - base.redComponent) + abs(c.greenComponent - base.greenComponent)
                    + abs(c.blueComponent - base.blueComponent)
                if d > 0.2 { count += 1 }
            }
        }
        return count
    }

    private func sortChevronChecks() {
        let none = sortInkPixels(nil), asc = sortInkPixels(true), desc = sortInkPixels(false)
        check(none > 0 && asc > 0 && desc > 0, "sort chevrons draw ink", "none \(none) asc \(asc) desc \(desc)")
        check(asc < none && desc < none, "a sorted column shows one chevron, not the pair", "none \(none) asc \(asc) desc \(desc)")
    }

    private func finish() -> Bool {
        sortChevronChecks()
        checkScrollerOnBottomEdge()
        for failure in failures { print("FAIL \(failure)") }
        print("selftest: \(passes) passed, \(failures.count) failed")
        return failures.isEmpty
    }

    // MARK: Column resize keeps header and cells together

    private func resizeChecks() async {
        let test = ResizeSyncTest(grid: grid)
        let right = Array(repeating: CGFloat(9), count: 12)
        let left = Array(repeating: CGFloat(-9), count: 12)
        for (name, deltas, burst) in [("wider", right, 1), ("narrower", left, 1), ("wider, 3 events a frame", right, 3),
                                      ("narrower, 3 events a frame", left, 3)] {
            let result = await test.drag(column: 2, deltas: deltas, burst: burst)
            print(String(format: "resize %@: %d steps, %d header frames, lag %d frames, separator gap %.2f pt", name,
                         result.steps, result.headerFrames, result.lagFrames, result.maxPixelGap))
            for failure in result.failures.prefix(4) { print("  \(failure)") }
            check(result.widthChanged, "resize \(name): the drag changed the width")
            check(result.steps >= 10 && result.headerFrames >= 10 && result.lagFrames == 0, "resize \(name): cells move in the same frame as the header",
                  "\(result.steps) steps, lag \(result.lagFrames) frames")
            check(result.maxPixelGap <= 0.5, "resize \(name): header and cell separators line up",
                  String(format: "gap %.2f pt", result.maxPixelGap))
        }

        // Drag a column by its header past its neighbour: on every frame the cells match the header.
        let before = grid.columnOrder
        let move = await test.drag(column: 1, deltas: Array(repeating: 14, count: 16), burst: 1, moveColumn: true)
        print(String(format: "reorder: %d steps, lag %d frames, separator gap %.2f pt, order %@", move.steps, move.lagFrames,
                     move.maxPixelGap, "\(Array(move.order.prefix(4)))"))
        for failure in move.failures.prefix(4) { print("  \(failure)") }
        check(move.order != before, "dragging a header moves the column", "\(Array(move.order.prefix(4)))")
        check(move.lagFrames == 0 && move.maxPixelGap <= 0.5, "reorder: cells match the header on every frame",
              String(format: "lag %d, gap %.2f", move.lagFrames, move.maxPixelGap))
        for (display, column) in before.enumerated() {
            if let from = grid.columnOrder.firstIndex(of: column), from != display { grid.table.moveColumn(from, toColumn: display) }
        }
        check(grid.columnOrder == before, "column order restored")
    }

    // MARK: Column popover

    private func columnPopoverChecks() async {
        guard let demo = grid.delegate as? GridDemo else { return check(false, "demo delegate") }
        source.load(.wide)
        grid.reloadData()
        grid.selectCell(row: 0, column: 0)

        // The header button opens the popover; so does a right-click on the header.
        grid.window?.displayIfNeeded()
        guard let header = grid.table.headerView as? GridHeaderView else { return check(false, "grid header view") }
        let statusDisplay = grid.displayColumns.firstIndex { $0.dataIndex == 8 } ?? 8
        // A real click can only land on a button that is on screen.
        grid.table.scrollColumnToVisible(statusDisplay)
        grid.window?.displayIfNeeded()
        let button = header.buttonRect(forColumn: statusDisplay)
        header.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: button.midX, y: button.midY), in: header))
        try? await Task.sleep(for: .milliseconds(50))
        check(grid.columnPopover?.column == 8 && grid.columnPopover?.isShown == true, "header button opens the column popover",
              "column \(String(describing: grid.columnPopover?.column)) shown \(String(describing: grid.columnPopover?.isShown))")
        grid.columnPopover?.close()
        header.rightMouseDown(with: mouse(.rightMouseDown, at: NSPoint(x: header.headerRect(ofColumn: 3).midX, y: 10), in: header))
        check(grid.columnPopover?.column == 3, "right-click on a header opens its popover")
        grid.columnPopover?.close()

        // Type a value and press Return: that is the whole gesture.
        grid.showColumnPopover(column: 8)
        if let popover = grid.columnPopover {
            popover.valueField.stringValue = "paid"
            popover.applyFilter()
        }
        check(demo.demoFilters[8] == GridColumnFilter(op: .contains, value: "paid"), "value + Return applies a filter",
              "\(String(describing: demo.demoFilters[8]))")
        check(grid.displayColumns[statusDisplay].gridHeaderCell.isFiltered, "the header shows the column as filtered")
        check(grid.columnPopover == nil, "the popover closes after applying")

        // Reopened, it shows the filter in force, and Clear Filter removes it.
        grid.showColumnPopover(column: 8)
        check(grid.columnPopover?.currentDraft() == GridColumnFilter(op: .contains, value: "paid"), "the popover opens with the current filter")
        grid.columnPopover?.close()
        grid.delegate?.grid(grid, clearFilterForColumn: 8)
        grid.columnFiltersDidChange()
        check(!grid.displayColumns[statusDisplay].gridHeaderCell.isFiltered, "clearing removes the indicator")

        // Numbers get number operators; between needs both values.
        grid.showColumnPopover(column: 3)
        if let popover = grid.columnPopover {
            check(popover.currentDraft().op == .equal, "a numeric column starts with =")
            popover.valueField.stringValue = "10"
            popover.applyFilter()
        }
        check(demo.demoFilters[3]?.value == "10", "numeric filter applied")

        // Top values come from the owner, lazily.
        grid.showColumnPopover(column: 8)
        let deadline = Date().addingTimeInterval(2)
        while grid.columnPopover?.topValuesState == .waiting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if case .shown(let n)? = grid.columnPopover?.topValuesState {
            check(n > 0 && n <= 12, "top values shown (\(n))")
        } else {
            check(false, "top values shown", "\(String(describing: grid.columnPopover?.topValuesState))")
        }
        grid.columnPopover?.close()

        // Sort from the popover goes to the owner.
        grid.delegate?.grid(grid, requestSort: false, column: 3, additive: false)
        check(demo.lastSortRequest?.column == 3 && demo.lastSortRequest?.ascending == false && grid.sortState(ofColumn: 3) == false,
              "sort from the popover")
        grid.delegate?.grid(grid, requestSort: nil, column: 3, additive: false)

        // List text round-trips through the IN editor.
        let list = ["a", "b, c", "it's", " pad "]
        check(GridColumnPopover.parseList(GridColumnPopover.listText(list)) == list, "IN list text round-trips")

        // Hide a selected column; the focus moves to a neighbour; Columns… brings it back in place.
        grid.selectCell(row: 4, column: 5)
        grid.setColumn(5, hidden: true)
        check(grid.hiddenColumns == [5] && !grid.columnOrder.contains(5), "hide a column")
        check(grid.focusedCell.map { $0.column != 5 && $0.row == 4 } == true, "focus leaves a hidden column")
        grid.window?.displayIfNeeded()
        grid.copySelection()
        let menu = grid.columnsMenu()
        check(menu.items.first { $0.title == source.gridColumns[5].name }?.state == .off, "Columns… shows the hidden one unticked")
        grid.setColumn(5, hidden: false)
        check(grid.columnOrder.prefix(7) == [0, 1, 2, 3, 4, 5, 6], "a shown column goes back in its place", "\(grid.columnOrder.prefix(7))")
        for c in 0..<(grid.columns.count) where c != 2 { grid.setColumn(c, hidden: true) }
        check(grid.columnOrder == [2], "every column but one can be hidden", "\(grid.columnOrder)")
        grid.setColumn(2, hidden: true)
        check(grid.columnOrder == [2], "the last shown column cannot be hidden")
        grid.window?.displayIfNeeded()
        grid.showAllColumns()
        check(grid.columnOrder == Array(0..<grid.columns.count), "Show All Columns")

        // A column sized on open shows its whole name in the header.
        source.load(.wide)
        grid.reloadData()
        let cut = grid.displayColumns.filter { $0.width + 0.5 < $0.gridHeaderCell.preferredWidth && $0.width < 320 }
        check(cut.isEmpty, "fitted columns never cut their header name", cut.map(\.resultColumn.name).joined(separator: ", "))

        // Size to fit is capped.
        grid.sizeColumnToFit(10)
        check(grid.width(ofColumn: 10) <= Theme.Grid.maxFitWidth, "size to fit is capped")
    }

    // MARK: Mouse

    /// Real mouse events, posted ahead so the grid's tracking loops find them.
    private func mouseChecks() {
        source.load(.wide)
        grid.reloadData()
        grid.selectCell(row: 0, column: 0)
        grid.window?.displayIfNeeded()
        let table = grid.table

        // Drag from one cell to another selects the rectangle.
        let from = grid.cellRect(row: 2, displayColumn: 1)
        let to = grid.cellRect(row: 5, displayColumn: 3)
        post(mouse(.leftMouseDragged, at: NSPoint(x: to.midX, y: to.midY), in: table))
        post(mouse(.leftMouseUp, at: NSPoint(x: to.midX, y: to.midY), in: table))
        table.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: from.midX, y: from.midY), in: table))
        if let range = grid.selectedRange {
            check(range.rows == 2...5 && range.columns == [1, 2, 3], "drag selects a rectangle", "\(range.rows) \(range.columns)")
        } else { check(false, "drag selects a rectangle") }

        // Drag past the bottom edge autoscrolls and keeps extending.
        let clip = grid.scrollView.contentView
        let before = clip.bounds.origin.y
        let below = NSPoint(x: from.midX, y: clip.bounds.maxY + 40)
        for _ in 0..<6 { post(mouse(.leftMouseDragged, at: below, in: table)) }
        post(mouse(.leftMouseUp, at: below, in: table))
        table.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: from.midX, y: from.midY), in: table))
        check(clip.bounds.origin.y > before && (grid.selectedRange?.rows.upperBound ?? 0) > 5,
              "dragging below the grid scrolls and extends", "scrolled \(clip.bounds.origin.y - before)")

        // Gutter drag selects whole rows.
        grid.selectCell(row: 0, column: 0)
        let gutter = grid.gutter
        func gutterPoint(_ row: Int) -> NSPoint {
            let rect = gutter.convert(table.rect(ofRow: row), from: table)
            return NSPoint(x: gutter.bounds.midX, y: rect.midY)
        }
        post(mouse(.leftMouseDragged, at: gutterPoint(3), in: gutter))
        post(mouse(.leftMouseUp, at: gutterPoint(3), in: gutter))
        gutter.mouseDown(with: mouse(.leftMouseDown, at: gutterPoint(1), in: gutter))
        check(grid.selectedRange?.isWholeRows == true && grid.selectedRange?.rows == 1...3, "gutter drag selects whole rows",
              "\(String(describing: grid.selectedRange))")

        // A click while editing commits the edit and moves.
        grid.selectCell(row: 7, column: 6)
        grid.beginEditing(initialText: "Clicked away")
        let other = grid.cellRect(row: 9, displayColumn: 6)
        post(mouse(.leftMouseUp, at: NSPoint(x: other.midX, y: other.midY), in: table))
        table.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: other.midX, y: other.midY), in: table))
        check(grid.editor == nil && source.gridCell(row: 7, column: 6) == .text("Clicked away"), "click elsewhere commits the edit")
        check(grid.focusedCell.map { $0.row == 9 } == true, "and selects the clicked cell")

        // Right-click on a cell outside the selection selects it first.
        grid.selectCell(row: 0, column: 0)
        let unselected = grid.cellRect(row: 11, displayColumn: 4)
        let menu = table.menu(for: mouse(.rightMouseDown, at: NSPoint(x: unselected.midX, y: unselected.midY), in: table))
        check(menu != nil && grid.focusedCell.map { $0.row == 11 && $0.column == 4 } == true, "context menu selects the cell under it")
        // Below the last row there is no cell and no menu.
        let empty = DemoSource(shape: .columns)
        grid.dataSource = empty
        grid.reloadData()
        check(table.menu(for: mouse(.rightMouseDown, at: NSPoint(x: 20, y: 22 * 10), in: table)) == nil, "no menu below the rows")
        grid.dataSource = source
        grid.reloadData()
    }

    // MARK: Odd states

    private func robustnessChecks() {
        guard let window = grid.window else { return }
        source.load(.wide)
        grid.reloadData()
        grid.selectCell(row: 3, column: 3)

        // A tiny window lays out and draws.
        let original = window.frame
        window.setContentSize(NSSize(width: 60, height: 40))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        key(.downArrow); key(.rightArrow)
        window.setFrame(original, display: true)
        check(true, "a tiny window does not crash")

        // A result replaced while the popover and the viewer are open closes both.
        grid.selectCell(row: 1, column: 11)
        grid.showValueViewer()
        grid.showColumnPopover(column: 8)
        source.load(.tall)
        grid.reloadData()
        check(grid.columnPopover == nil && grid.valueViewer == nil, "a new result closes the popovers")
        window.displayIfNeeded()

        // No columns at all, then no rows.
        let nothing = EmptySource(columns: [], rows: 0)
        grid.dataSource = nothing
        grid.reloadData()
        window.displayIfNeeded()
        key(.downArrow); key(.tab); key(.end)
        grid.table.selectAll(nil)
        grid.copySelection()
        check(grid.selectedRange == nil && grid.rowCount == 0, "zero columns: keys, select all and copy do nothing")
        let noRows = EmptySource(columns: [ResultColumn(name: "a", typeName: "INT", kind: .integer)], rows: 0)
        grid.dataSource = noRows
        grid.reloadData()
        window.displayIfNeeded()
        key(.downArrow); key(.pageDown)
        grid.showColumnPopover(column: 0)
        grid.columnPopover?.close()
        grid.sizeColumnToFit(0)
        check(grid.selectedRange == nil, "zero rows: keys and the popover are safe")
        grid.dataSource = source
        source.load(.wide)
        grid.reloadData()

        // Placeholder cells: drawn, and editing them starts empty.
        let placeholder = EmptySource(columns: [ResultColumn(name: "a", typeName: "INT", kind: .integer),
                                                ResultColumn(name: "b", typeName: "VARCHAR", kind: .text)], rows: 2)
        placeholder.placeholderText = "DEFAULT"
        grid.dataSource = placeholder
        grid.reloadData()
        window.displayIfNeeded()
        grid.selectCell(row: 1, column: 1)
        grid.beginEditing(initialText: nil)
        check((grid.window?.firstResponder as? NSTextView)?.string == "", "editing a placeholder cell starts empty")
        grid.endEditing(commit: false)
        grid.dataSource = source
        grid.reloadData()
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: grid.window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    }

    private func post(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: false)
    }

    private enum Key {
        case upArrow, downArrow, leftArrow, rightArrow, tab, home, end, pageDown, escape, `return`, delete

        var characters: String {
            switch self {
            case .upArrow: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
            case .downArrow: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
            case .leftArrow: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            case .rightArrow: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
            case .home: return String(UnicodeScalar(NSHomeFunctionKey)!)
            case .end: return String(UnicodeScalar(NSEndFunctionKey)!)
            case .pageDown: return String(UnicodeScalar(NSPageDownFunctionKey)!)
            case .tab: return "\t"
            case .escape: return "\u{1B}"
            case .return: return "\r"
            case .delete: return "\u{7F}"
            }
        }

        var code: UInt16 {
            switch self {
            case .upArrow: return 126
            case .downArrow: return 125
            case .leftArrow: return 123
            case .rightArrow: return 124
            case .home: return 115
            case .end: return 119
            case .pageDown: return 121
            case .tab: return 48
            case .escape: return 53
            case .return: return 36
            case .delete: return 51
            }
        }
    }

    /// Run last: it changes scroller settings.
    private func checkScrollerOnBottomEdge() {
        // A bottom inset (room for the pager pill) must not lift the horizontal scroller
        // into the middle of the rows: it stays on the bottom edge.
        grid.scrollView.hasHorizontalScroller = true
        grid.scrollView.scrollerStyle = .legacy
        grid.bottomContentInset = 60
        grid.scrollView.tile()
        grid.layoutSubtreeIfNeeded()
        if let scroller = grid.scrollView.horizontalScroller {
            let frame = scroller.frame
            let bounds = grid.scrollView.bounds
            let gapToBottom = grid.scrollView.isFlipped ? bounds.maxY - frame.maxY : frame.minY - bounds.minY
            check(abs(gapToBottom) < 1.5, "horizontal scroller sits on the bottom edge (gap \(gapToBottom) pt)")
        } else { check(false, "no horizontal scroller") }
        grid.bottomContentInset = 0
        grid.scrollView.scrollerStyle = .overlay
    }

    private func key(_ key: Key?, _ modifiers: NSEvent.ModifierFlags = [], characters: String? = nil) {
        var flags = modifiers
        if let key, [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .pageDown].contains(key) {
            flags.insert([.function, .numericPad])
        }
        let text = characters ?? key?.characters ?? ""
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: grid.window?.windowNumber ?? 0, context: nil,
                                           characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: false, keyCode: key?.code ?? 6) else { return }
        grid.table.keyDown(with: event)
    }

    private func expectFocus(_ row: Int, _ column: Int, _ what: String) {
        let selection = grid.selection
        check(selection.focusRow == row && selection.focusColumn == column,
              "\(what): focus at \(selection.focusRow),\(selection.focusColumn), wanted \(row),\(column)")
    }

    private func check(_ condition: Bool, _ what: String, _ detail: String) {
        check(condition, condition ? what : "\(what) — \(detail)")
    }

    private func check(_ condition: Bool, _ what: String) {
        if condition { passes += 1 } else { failures.append(what) }
    }
}

/// A small hand-made source for odd shapes: no columns, no rows, placeholder cells.
@MainActor
private final class EmptySource: GridDataSource {
    let gridColumns: [ResultColumn]
    let gridRowCount: Int
    var placeholderText: String?

    init(columns: [ResultColumn], rows: Int) {
        gridColumns = columns
        gridRowCount = rows
    }

    func gridCell(row: Int, column: Int) -> CellValue { placeholderText == nil ? .text("\(row)") : .text("") }
    func gridCellState(row: Int, column: Int) -> GridCellState { placeholderText.map { .placeholder($0) } ?? .normal }
    func gridCanEdit(row: Int, column: Int) -> Bool { true }
}
