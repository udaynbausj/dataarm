import AppKit
import DataArmCore

/// A spreadsheet-style grid for query results. Knows nothing about MySQL: rows come from a
/// `GridDataSource`, and everything the user does goes out through a `GridViewDelegate`.
///
/// How it draws: `NSTableView` gives us the header, column resizing and reordering, fit-to-content on
/// double-click, and the scroll geometry. It does not draw cells. One `GridCanvasView`, kept exactly over the
/// visible part of the table, draws every visible cell with Core Text in a single pass.
///
/// Why not cell views: NSTableView makes a view for every column of a visible row, not just the visible
/// columns, so a 30-column result meant over 1,000 views to redraw per frame of fast scrolling.
/// Why not one drawn view per row: a row is as wide as all its columns, and AppKit re-renders the visible part
/// of such wide views on every sideways scroll (measured 13 ms a frame). The canvas costs about 1 ms of
/// drawing per frame and its backing store is the size of the window, whatever the data size.
@MainActor
final class GridView: NSView {
    weak var dataSource: GridDataSource? {
        didSet {
            // Popovers belong to the rows they were opened on.
            guard dataSource !== oldValue else { return }
            valueViewer?.close()
            valueViewer = nil
            columnPopover?.close()
            columnPopover = nil
        }
    }
    weak var delegate: GridViewDelegate?

    /// Shown in the middle of the grid when there are no rows.
    var emptyMessage = "No rows" {
        didSet {
            emptyLabel.stringValue = emptyMessage
            needsLayout = true
        }
    }

    let scrollView = NSScrollView()
    let table = GridTableView()
    let gutter = GridGutterView()
    let canvas = GridCanvasView()
    let renderer = CellRenderer()
    private let headerView = GridHeaderView(frame: NSRect(x: 0, y: 0, width: 100, height: Theme.Grid.headerHeight))
    private let emptyLabel = NSTextField(labelWithString: "No rows")

    private(set) var columns: [ResultColumn] = []
    private(set) var rowCount = 0
    /// Table columns left to right as shown, and the x where each starts (plus the total width at the end).
    /// Kept here because `NSTableView.tableColumns` copies an array on every call.
    private(set) var displayColumns: [GridTableColumn] = []
    private(set) var columnX: [CGFloat] = [0]
    /// Display position of each data column; -1 when the column is hidden.
    private(set) var displayIndexOfColumn: [Int] = []
    /// Widths the owner set or the user chose, by column name. Survives `reloadData()`.
    private var rememberedWidths: [String: CGFloat] = [:]

    private(set) var selection = GridSelection.none
    private(set) var sortColumn: Int?
    private(set) var sortAscending = true

    var editor: GridCellEditor?
    var valueViewer: ValueViewerPopover?
    /// The column popover, while it is open.
    private(set) var columnPopover: GridColumnPopover?
    /// Columns the user hid. They leave the table, so display positions only ever count shown columns.
    private var hiddenTableColumns: [GridTableColumn] = []

    /// Called each time the header or the canvas draws, with the window x of the right edge of display
    /// column `probeColumn` as that view drew it. The resize self-test uses it to prove both move together.
    var drawProbe: ((_ fromHeader: Bool, _ edgeX: CGFloat) -> Void)?
    var probeColumn = 0

    /// Time spent drawing cells since the last reset. Read by the scroll benchmark.
    var drawStats = DrawStats()
    struct DrawStats {
        var seconds: CFTimeInterval = 0
        var cells = 0
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        fatalError("GridView is built in code")
    }

    // MARK: Public API

    /// Re-read everything from the data source. Cheap for any row count: only visible rows are touched.
    func reloadData() {
        endEditing(commit: false)
        // A viewer shows one value of the old rows; it would go stale.
        valueViewer?.close()
        valueViewer = nil
        renderer.use(effectiveAppearance)
        let newColumns = dataSource?.gridColumns ?? []
        let columnsChanged = newColumns != columns
        if columnsChanged {
            columnPopover?.close()
            columnPopover = nil
            rebuildColumns(newColumns)
        }
        rowCount = dataSource?.gridRowCount ?? 0
        renderer.invalidateAll()
        table.reloadData()
        if columnsChanged { fitNewColumns() }
        clampSelection()
        redrawRows()
        afterRowCountChange()
        columnFiltersDidChange()
    }

    /// Rows were added at the end. Keeps the scroll position and selection; costs nothing per existing row.
    func rowsAppended(count: Int) {
        guard count > 0 else { return }
        rowCount = dataSource?.gridRowCount ?? rowCount + count
        table.noteNumberOfRowsChanged()
        afterRowCountChange()
    }

    /// Redraw some cells after their values or states changed. `columns` are data-column indices; nil means all.
    func reloadCells(rows: IndexSet, columns: IndexSet? = nil) {
        let columnList = columns.map(Array.init) ?? Array(0..<self.columns.count)
        if rows.count * columnList.count > 20_000 {
            renderer.invalidateAll()
        } else {
            for row in rows {
                for column in columnList { renderer.invalidate(row: row, column: column) }
            }
        }
        if !rows.isEmpty { redrawRows() }
    }

    /// Show the sort arrow on `column` (a data-column index), or on no column. The owner does the sorting.
    func setSort(column: Int?, ascending: Bool) {
        sortColumn = column
        sortAscending = ascending
        for tableColumn in displayColumns {
            let cell = tableColumn.gridHeaderCell
            cell.sortAscending = tableColumn.dataIndex == column ? ascending : nil
        }
        headerView.needsDisplay = true
    }

    /// Column widths by column name, so the owner can remember them per table.
    var columnWidths: [String: CGFloat] {
        get {
            var result: [String: CGFloat] = [:]
            for column in displayColumns { result[column.resultColumn.name] = column.width }
            return result
        }
        set {
            rememberedWidths.merge(newValue) { _, new in new }
            for column in displayColumns {
                if let width = newValue[column.resultColumn.name] { column.width = width }
            }
            updateColumnGeometry()
        }
    }

    func width(ofColumn column: Int) -> CGFloat {
        displayColumns.first { $0.dataIndex == column }?.width ?? 0
    }

    func setWidth(_ width: CGFloat, ofColumn column: Int) {
        guard let tableColumn = displayColumns.first(where: { $0.dataIndex == column }) else { return }
        tableColumn.width = width
        rememberedWidths[tableColumn.resultColumn.name] = tableColumn.width
        updateColumnGeometry()
    }

    /// Data-column indices left to right, after any reordering by the user.
    var columnOrder: [Int] { displayColumns.map(\.dataIndex) }

    /// The selected rectangle in data columns, or nil when nothing is selected.
    var selectedRange: GridRange? {
        guard !selection.isEmpty, !displayColumns.isEmpty, rowCount > 0 else { return nil }
        let columnRange = selection.isWholeRows ? 0...(displayColumns.count - 1) : selection.columnRange
        return GridRange(rows: selection.rowRange,
                         columns: columnRange.map { displayColumns[$0].dataIndex },
                         isWholeRows: selection.isWholeRows)
    }

    /// The focused cell as (row, data column).
    var focusedCell: (row: Int, column: Int)? {
        guard !selection.isEmpty, selection.focusColumn < displayColumns.count else { return nil }
        return (selection.focusRow, displayColumns[selection.focusColumn].dataIndex)
    }

    /// Select one cell by data column and scroll it into view.
    func selectCell(row: Int, column: Int) {
        guard let display = displayColumns.firstIndex(where: { $0.dataIndex == column }) else { return }
        setSelection(.cell(row, display), scrollToFocus: true)
    }

    func selectAllCells() {
        guard rowCount > 0, !displayColumns.isEmpty else { return }
        // The focus is one corner of the rectangle, so "everything" puts it top-left. No scrolling.
        setSelection(GridSelection(focusRow: 0, focusColumn: 0, anchorRow: rowCount - 1,
                                   anchorColumn: displayColumns.count - 1, isWholeRows: true),
                     scrollToFocus: false)
    }

    // MARK: Column popover, filters, hidden columns

    /// Ask the delegate again which columns are filtered and redraw the header indicators.
    /// Call after changing filters from outside the popover (a filter bar, a chip).
    func columnFiltersDidChange() {
        let filters = delegate.map { d in displayColumns.map { d.grid(self, filterFor: $0.dataIndex) != nil } }
        for (i, column) in displayColumns.enumerated() {
            column.gridHeaderCell.isFiltered = filters?[i] ?? false
        }
        headerView.needsDisplay = true
    }

    /// The sort arrow shown on `column` (data index): true ascending, false descending, nil none.
    func sortState(ofColumn column: Int) -> Bool? {
        (displayColumns + hiddenTableColumns).first { $0.dataIndex == column }?.gridHeaderCell.sortAscending
    }

    /// Open the column popover under the header of `column` (data index).
    func showColumnPopover(column: Int) {
        guard let display = displayColumns.firstIndex(where: { $0.dataIndex == column }) else { return }
        endEditing(commit: true)
        columnPopover?.close()
        let popover = GridColumnPopover(grid: self, column: column)
        popover.onClose = { [weak self, weak popover] in
            guard let self, let popover, self.columnPopover === popover else { return }
            self.columnPopover = nil
            self.headerView.popoverColumn = nil
            self.headerView.needsDisplay = true
        }
        columnPopover = popover
        headerView.popoverColumn = display
        headerView.needsDisplay = true
        // A popover will not open from a point off screen, so bring a half-hidden column in first.
        table.scrollColumnToVisible(display)
        headerView.layoutSubtreeIfNeeded()
        let visible = headerView.visibleRect
        var anchor = headerView.buttonRect(forColumn: display).intersection(visible)
        if anchor.isEmpty { anchor = headerView.headerRect(ofColumn: display).intersection(visible) }
        if anchor.isEmpty { anchor = NSRect(x: visible.midX, y: visible.minY, width: 1, height: visible.height) }
        popover.show(relativeTo: anchor, of: headerView)
    }

    /// Room under the last row, so it can scroll clear of something floating over the grid (a pager pill).
    var bottomContentInset: CGFloat = 0 {
        didSet {
            guard bottomContentInset != oldValue else { return }
            var insets = scrollView.contentInsets
            insets.bottom = bottomContentInset
            scrollView.contentInsets = insets
            // The content inset already lifts the scrollers by the same amount. Cancel that,
            // so the horizontal scroller stays on the bottom edge and not in the middle of the rows.
            scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -bottomContentInset, right: 0)
            positionCanvas()
        }
    }

    /// The sort chevrons in a header were clicked: the same as a click on the column name.
    func headerSortClicked(column: Int) {
        endEditing(commit: true)
        delegate?.grid(self, didClickHeaderOf: column)
    }

    /// Show the header button of `column` as if the mouse were over it. For screenshots.
    func simulateHeaderHover(column: Int) {
        guard let display = displayColumns.firstIndex(where: { $0.dataIndex == column }) else { return }
        headerView.popoverColumn = display
    }

    /// Data indices of the columns the user hid.
    var hiddenColumns: Set<Int> { Set(hiddenTableColumns.map(\.dataIndex)) }

    /// Hide or show a column. The last shown column cannot be hidden.
    func setColumn(_ column: Int, hidden: Bool) {
        let focusData = focusedCell?.column
        if hidden {
            guard displayColumns.count > 1,
                  let tableColumn = displayColumns.first(where: { $0.dataIndex == column }) else { return }
            endEditing(commit: true)
            table.removeTableColumn(tableColumn)
            hiddenTableColumns.append(tableColumn)
        } else {
            guard let i = hiddenTableColumns.firstIndex(where: { $0.dataIndex == column }) else { return }
            let tableColumn = hiddenTableColumns.remove(at: i)
            // Put it back after the shown column that comes before it in the data.
            let target = displayColumns.filter { $0.dataIndex < column }.count
            table.addTableColumn(tableColumn)
            table.moveColumn(table.numberOfColumns - 1, toColumn: min(target, table.numberOfColumns - 1))
        }
        updateColumnGeometry()
        // Keep the focus on the same data column if it is still shown; else on its neighbour.
        if !selection.isEmpty {
            let display = focusData.flatMap { data in displayColumns.firstIndex { $0.dataIndex == data } }
            let fallback = min(selection.focusColumn, displayColumns.count - 1)
            selection = .cell(min(selection.focusRow, max(rowCount - 1, 0)), display ?? fallback)
            if rowCount == 0 { selection = .none }
            delegate?.gridSelectionDidChange(self)
        }
        columnFiltersDidChange()
        redrawRows()
        delegate?.gridColumnLayoutDidChange(self)
    }

    /// Every column with a tick for the shown ones; choosing one toggles it.
    func columnsMenu() -> NSMenu {
        let menu = NSMenu(title: "Columns")
        menu.autoenablesItems = false
        let hidden = hiddenColumns
        for (index, column) in columns.enumerated() {
            let item = NSMenuItem(title: column.name, action: #selector(toggleColumnFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = hidden.contains(index) ? .off : .on
            item.isEnabled = hidden.contains(index) || displayColumns.count > 1
            menu.addItem(item)
        }
        if !hidden.isEmpty {
            menu.addItem(.separator())
            let all = NSMenuItem(title: "Show All Columns", action: #selector(showAllColumns), keyEquivalent: "")
            all.target = self
            menu.addItem(all)
        }
        return menu
    }

    @objc private func toggleColumnFromMenu(_ sender: NSMenuItem) {
        setColumn(sender.tag, hidden: !hiddenColumns.contains(sender.tag))
    }

    @objc func showAllColumns() {
        for column in hiddenColumns.sorted() { setColumn(column, hidden: false) }
    }

    /// Fit `column` (data index) to its header and the rows on screen, as a double-click on its edge does.
    func sizeColumnToFit(_ column: Int) {
        guard let display = displayColumns.firstIndex(where: { $0.dataIndex == column }) else { return }
        let width = tableView(table, sizeToFitWidthOfColumn: display)
        displayColumns[display].width = width
        rememberedWidths[displayColumns[display].resultColumn.name] = width
        updateColumnGeometry()
        delegate?.gridColumnLayoutDidChange(self)
    }

    // MARK: Setup

    private func setUp() {
        table.grid = self
        table.style = .fullWidth
        table.rowHeight = Theme.Grid.rowHeight
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.allowsColumnSelection = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsTypeSelect = false
        table.selectionHighlightStyle = .none
        table.gridStyleMask = []
        table.focusRingType = .none
        // Clear, so the huge table never paints a background of its own; the clip view does.
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.headerView = headerView
        headerView.grid = self
        table.dataSource = self
        table.delegate = self

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.Colors.gridBackground
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.postsBoundsChangedNotifications = true

        canvas.grid = self
        table.addSubview(canvas)
        gutter.grid = self
        gutter.clipsToBounds = true

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        addSubview(scrollView)
        addSubview(gutter)
        addSubview(emptyLabel)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clipViewDidScroll),
                           name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        // The canvas follows the visible rect, which moves when the table or the clip view changes size.
        table.postsFrameChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(tableFrameDidChange),
                           name: NSView.frameDidChangeNotification, object: table)
        center.addObserver(self, selector: #selector(tableFrameDidChange),
                           name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        center.addObserver(self, selector: #selector(columnDidResize(_:)),
                           name: NSTableView.columnDidResizeNotification, object: table)
        center.addObserver(self, selector: #selector(columnDidMove(_:)),
                           name: NSTableView.columnDidMoveNotification, object: table)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(windowKeyChanged),
                           name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowKeyChanged),
                           name: NSWindow.didResignKeyNotification, object: window)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderer.use(effectiveAppearance)
        redrawRows()
        gutter.needsDisplay = true
        headerView.needsDisplay = true
    }

    override func layout() {
        super.layout()
        // Row numbers can be switched off in the view options.
        gutter.isHidden = !Theme.Grid.showsRowNumbers
        let gutterWidth = Theme.Grid.showsRowNumbers ? gutter.preferredWidth : 0
        gutter.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        scrollView.frame = NSRect(x: gutterWidth, y: 0, width: max(0, bounds.width - gutterWidth), height: bounds.height)
        positionCanvas()
        let labelSize = emptyLabel.fittingSize
        let contentHeight = bounds.height - Theme.Grid.headerHeight
        emptyLabel.frame = NSRect(x: (bounds.width - labelSize.width) / 2,
                                  y: (contentHeight - labelSize.height) / 2,
                                  width: labelSize.width, height: labelSize.height).integral
    }

    // MARK: Columns

    private func rebuildColumns(_ newColumns: [ResultColumn]) {
        // Remember what the user did to the old columns before they go.
        for column in displayColumns { rememberedWidths[column.resultColumn.name] = column.width }
        for column in table.tableColumns { table.removeTableColumn(column) }
        hiddenTableColumns = []
        columns = newColumns
        for (index, resultColumn) in newColumns.enumerated() {
            let tableColumn = GridTableColumn(dataIndex: index, column: resultColumn)
            tableColumn.grid = self
            tableColumn.width = rememberedWidths[resultColumn.name] ?? Theme.Grid.defaultColumnWidth
            tableColumn.gridHeaderCell.sortAscending = index == sortColumn ? sortAscending : nil
            table.addTableColumn(tableColumn)
        }
        updateColumnGeometry()
        selection = .none
    }

    /// Size columns the user has not sized yet to their header and first rows, like a spreadsheet does on open.
    private func fitNewColumns() {
        let sampleRows = 0..<min(rowCount, 40)
        for tableColumn in displayColumns where rememberedWidths[tableColumn.resultColumn.name] == nil {
            let fitted = fittingWidth(for: tableColumn, rows: sampleRows)
            tableColumn.width = min(max(fitted, minimumWidth(for: tableColumn.resultColumn.kind)), 320)
        }
        updateColumnGeometry()
    }

    private func minimumWidth(for kind: ColumnKind) -> CGFloat {
        switch kind {
        case .boolean, .bit, .year: return 56
        case .integer, .decimal, .float: return 64
        default: return 80
        }
    }

    func fittingWidth(for tableColumn: GridTableColumn, rows: Range<Int>) -> CGFloat {
        var width = tableColumn.gridHeaderCell.preferredWidth
        guard let dataSource else { return width }
        let column = tableColumn.dataIndex
        let kind = tableColumn.resultColumn.kind
        for row in rows {
            let entry = renderer.entry(row: row, column: column,
                                       value: { dataSource.gridCell(row: row, column: column) }, kind: kind)
            width = max(width, entry.width + Theme.Grid.cellPadding * 2 + 1)
        }
        return min(width.rounded(.up), Theme.Grid.maxFitWidth)
    }

    /// A column's width changed, on any path: a live drag on its edge, a double-click fit, code.
    /// Only the x positions move, so this skips re-reading the column list.
    func columnWidthChanged(_ column: GridTableColumn) {
        guard displayColumns.contains(where: { $0 === column }) else { return }
        recomputeColumnX()
        redrawRows()
        if editor != nil { positionEditor() }
    }

    /// Column edges as the table itself lays them out, so the cells sit exactly under the header.
    /// Summing `width` is not enough: the table gives its first column a few points more than its width.
    private func recomputeColumnX() {
        var xs: [CGFloat] = [0]
        xs.reserveCapacity(displayColumns.count + 1)
        let count = min(displayColumns.count, table.numberOfColumns)
        for index in 0..<count {
            xs.append(table.rect(ofColumn: index).maxX)
        }
        // Mid-change the list can run ahead of the table; never leave an edge missing.
        for column in displayColumns.dropFirst(count) { xs.append(xs[xs.count - 1] + column.width) }
        columnX = xs
    }

    func updateColumnGeometry() {
        displayColumns = table.tableColumns.compactMap { $0 as? GridTableColumn }
        recomputeColumnX()
        // -1 for hidden columns.
        var positions = Array(repeating: -1, count: columns.count)
        for (display, column) in displayColumns.enumerated() where column.dataIndex < positions.count {
            positions[column.dataIndex] = display
        }
        displayIndexOfColumn = positions
        redrawRows()
    }

    /// Display index of the column under `x`, or nil past the last column.
    func displayColumn(atX x: CGFloat, clamp: Bool) -> Int? {
        guard displayColumns.count > 0 else { return nil }
        if x < 0 { return clamp ? 0 : nil }
        if x >= columnX[displayColumns.count] { return clamp ? displayColumns.count - 1 : nil }
        // Binary search for the last start <= x.
        var low = 0
        var high = displayColumns.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if columnX[mid] <= x { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func row(atY y: CGFloat, clamp: Bool) -> Int? {
        guard rowCount > 0 else { return nil }
        let row = Int((y / Theme.Grid.rowHeight).rounded(.down))
        if row < 0 { return clamp ? 0 : nil }
        if row >= rowCount { return clamp ? rowCount - 1 : nil }
        return row
    }

    /// Cell frame in table coordinates.
    func cellRect(row: Int, displayColumn: Int) -> NSRect {
        // A hidden column's display index is -1; callers outside the grid may pass it.
        guard displayColumn >= 0, displayColumn < displayColumns.count else { return .zero }
        return NSRect(x: columnX[displayColumn], y: CGFloat(row) * Theme.Grid.rowHeight,
               width: columnX[displayColumn + 1] - columnX[displayColumn], height: Theme.Grid.rowHeight)
    }

    /// Arrives once, when a drag on a column edge ends; the cells already followed it via `columnWidthChanged`.
    @objc private func columnDidResize(_ note: Notification) {
        updateColumnGeometry()
        if let column = note.userInfo?["NSTableColumn"] as? GridTableColumn {
            rememberedWidths[column.resultColumn.name] = column.width
        }
        positionEditor()
        delegate?.gridColumnLayoutDidChange(self)
    }

    @objc private func columnDidMove(_ note: Notification) {
        guard let old = note.userInfo?["NSOldColumn"] as? Int,
              let new = note.userInfo?["NSNewColumn"] as? Int, old != new else { return }
        // Keep the selection on the same data columns.
        func remap(_ index: Int) -> Int {
            if index == old { return new }
            if old < new, index > old, index <= new { return index - 1 }
            if new < old, index >= new, index < old { return index + 1 }
            return index
        }
        if !selection.isEmpty {
            var moved = selection
            moved.focusColumn = remap(selection.focusColumn)
            moved.anchorColumn = selection.isSingleCell ? moved.focusColumn : remap(selection.anchorColumn)
            if !selection.isWholeRows && selection.columnRange.count > 1 {
                // A moved column can split a rectangle; fall back to the focused cell.
                moved.anchorColumn = moved.focusColumn
                moved.anchorRow = moved.focusRow
            }
            selection = moved
        }
        updateColumnGeometry()
        delegate?.gridColumnLayoutDidChange(self)
    }

    // MARK: Drawing

    /// The canvas always redraws as a whole; it only covers the screen, so that is cheap.
    func redrawRows() {
        canvas.needsDisplay = true
    }



    @objc private func clipViewDidScroll() {
        positionCanvas()
        gutter.needsDisplay = true
    }

    @objc private func tableFrameDidChange() {
        positionCanvas()
    }

    @objc private func windowKeyChanged() {
        selectionEmphasisChanged()
    }

    func selectionEmphasisChanged() {
        redrawSelectedRows()
        gutter.needsDisplay = true
    }

    private func redrawSelectedRows() {
        guard !selection.isEmpty else { return }
        redrawRows()
    }

    /// Draw the selection as if the grid had focus even when its window is not key. For screenshots.
    var drawsAsActive = false

    /// True when the selection should use the accent colour: our window is key and the grid has focus.
    var isSelectionActive: Bool {
        if drawsAsActive { return true }
        guard let window, window.isKeyWindow else { return false }
        if window.firstResponder === table { return true }
        if let editor, let responder = window.firstResponder as? NSView, responder.isDescendant(of: editor) { return true }
        return editor != nil && (window.firstResponder as? NSTextView)?.delegate === editor
    }

    /// Every fill the canvas uses, resolved once per appearance. All opaque: blended fills over the whole
    /// screen were the largest cost of a frame, so tints are mixed ahead of time in `Theme`.
    private struct CanvasColors {
        var appearance: NSAppearance.Name
        var background, stripe, currentRow, gridLine, gridLineVertical: CGColor
        var selection, selectionInactive, focus, focusInactive: CGColor
        var edited, editedMark, inserted, deleted: CGColor
    }
    private var cachedCanvasColors: CanvasColors?

    private func canvasColors(for appearance: NSAppearance) -> CanvasColors {
        let name = appearance.bestMatch(from: [.aqua, .darkAqua]) ?? appearance.name
        if let cached = cachedCanvasColors, cached.appearance == name { return cached }
        var made: CanvasColors?
        appearance.performAsCurrentDrawingAppearance {
            let c = Theme.Colors.self
            made = CanvasColors(appearance: name,
                                background: c.gridBackground.cgColor, stripe: c.alternateRow.cgColor,
                                currentRow: c.currentRow.cgColor, gridLine: c.gridLine.cgColor,
                                gridLineVertical: c.gridLineVertical.cgColor,
                                selection: c.selectionFill.cgColor, selectionInactive: c.selectionFillInactive.cgColor,
                                focus: c.focusRing.cgColor, focusInactive: c.focusRingInactive.cgColor,
                                edited: c.editedCell.cgColor, editedMark: c.editedMark.cgColor,
                                inserted: c.insertedRow.cgColor, deleted: c.deletedRow.cgColor)
        }
        cachedCanvasColors = made
        return made!
    }

    /// A Theme switch (zebra stripes, NULL style, header types, row numbers) was flipped: draw everything again.
    func themeSettingsChanged() {
        needsLayout = true
        renderer.styleChanged()
        cachedCanvasColors = nil
        headerView.needsDisplay = true
        gutter.needsDisplay = true
        redrawRows()
    }

    /// Keep the canvas exactly over the visible part of the table, snapped to whole pixels so text stays sharp.
    func positionCanvas() {
        let scale = window?.backingScaleFactor ?? 2
        let visible = table.visibleRect
        let minX = (visible.minX * scale).rounded(.down) / scale
        let minY = (visible.minY * scale).rounded(.down) / scale
        let maxX = (visible.maxX * scale).rounded(.up) / scale
        let maxY = (visible.maxY * scale).rounded(.up) / scale
        let frame = NSRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        if canvas.frame != frame { canvas.frame = frame }
        canvas.needsDisplay = true
    }

    /// Draw everything visible: row stripes, state tints, selection, text, grid lines and the focus ring.
    /// Coordinates inside are the table's; the canvas only shifts the origin.
    func drawCanvas(_ view: GridCanvasView, dirtyRect: NSRect) {
        let start = CACurrentMediaTime()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        renderer.use(view.effectiveAppearance)
        let origin = view.frame.origin
        context.translateBy(x: -origin.x, y: -origin.y)
        let area = dirtyRect.intersection(view.bounds).offsetBy(dx: origin.x, dy: origin.y)

        // Background, stripes and grid lines are opaque colours mixed ahead of time: blended fills over the
        // whole screen were the largest cost of a frame.
        let colors = canvasColors(for: view.effectiveAppearance)
        context.setFillColor(colors.background)
        context.fill(area)
        guard let dataSource, rowCount > 0, !displayColumns.isEmpty,
              let firstRow = row(atY: area.minY, clamp: true),
              let lastRow = row(atY: max(area.maxY - 0.01, 0), clamp: true),
              let firstColumn = displayColumn(atX: area.minX, clamp: true),
              let lastColumn = displayColumn(atX: max(area.maxX - 0.01, 0), clamp: true) else { return }

        let rowHeight = Theme.Grid.rowHeight
        let scale = window?.backingScaleFactor ?? 2
        let hairline = 1 / scale
        let baseline = Theme.Grid.baseline(for: renderer.font, in: rowHeight, scale: scale)
        let selectionActive = isSelectionActive
        let selectionFill = selectionActive ? colors.selection : colors.selectionInactive
        let dataRight = min(area.maxX, columnX[displayColumns.count])
        let currentRow = selection.isEmpty ? -1 : selection.focusRow
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        // Row grounds across the visible width: the focused cell's row, and stripes when they are on.
        if (firstRow...lastRow).contains(currentRow) {
            context.setFillColor(colors.currentRow)
            context.fill(CGRect(x: area.minX, y: CGFloat(currentRow) * rowHeight, width: area.width, height: rowHeight))
        }
        if Theme.Grid.zebraStripes {
            context.setFillColor(colors.stripe)
            for row in firstRow...lastRow where row % 2 == 1 && row != currentRow {
                context.fill(CGRect(x: area.minX, y: CGFloat(row) * rowHeight, width: area.width, height: rowHeight))
            }
        }

        // A column being dragged by its header: its cells follow the header, over the others.
        let (dragged, draggedShift) = draggedColumnShift()
        var order = Array(firstColumn...lastColumn)
        if dragged >= 0 {
            order.removeAll { $0 == dragged }
            if dragged < displayColumns.count { order.append(dragged) }
        }

        var cells = 0
        for row in firstRow...lastRow {
            let y = CGFloat(row) * rowHeight
            let rowSelected = selection.contains(row: row)
            for display in order {
                let tableColumn = displayColumns[display]
                let column = tableColumn.dataIndex
                let shift = display == dragged ? draggedShift : 0
                let cellRect = CGRect(x: columnX[display] + shift, y: y, width: columnX[display + 1] - columnX[display],
                                      height: rowHeight)
                if shift != 0 {
                    // Cover what it slides over with the row's own ground.
                    let ground = row == currentRow ? colors.currentRow
                        : (Theme.Grid.zebraStripes && row % 2 == 1 ? colors.stripe : colors.background)
                    context.setFillColor(ground)
                    context.fill(cellRect)
                }
                let state = dataSource.gridCellState(row: row, column: column)
                let selected = rowSelected && (selection.isWholeRows || selection.columnRange.contains(display))
                if selected {
                    context.setFillColor(selectionFill)
                    context.fill(cellRect)
                } else {
                    switch state {
                    case .normal: break
                    case .edited:
                        context.setFillColor(colors.edited)
                        context.fill(cellRect)
                    case .insertedRow, .placeholder:
                        context.setFillColor(colors.inserted)
                        context.fill(cellRect)
                    case .deletedRow:
                        context.setFillColor(colors.deleted)
                        context.fill(cellRect)
                    }
                }
                if state == .edited {
                    // The mark keeps an edit visible inside a selection too.
                    context.setFillColor(colors.editedMark)
                    context.fill(CGRect(x: cellRect.minX, y: y, width: 2, height: rowHeight))
                }
                let entry: CellRenderer.Entry
                if case .placeholder(let text) = state {
                    entry = renderer.placeholderEntry(text)
                } else {
                    entry = renderer.entry(row: row, column: column,
                                           value: { dataSource.gridCell(row: row, column: column) },
                                           kind: tableColumn.resultColumn.kind)
                }
                renderer.draw(entry, in: cellRect, baseline: baseline, alignRight: tableColumn.alignsRight,
                              strikeThrough: state == .deletedRow, context: context)
                cells += 1
            }
        }

        // Grid lines last, so tints never cover them. Column lines are fainter than row lines.
        let top = CGFloat(firstRow) * rowHeight
        let bottom = CGFloat(lastRow + 1) * rowHeight
        context.setFillColor(colors.gridLineVertical)
        for display in order {
            let shift = display == dragged ? draggedShift : 0
            context.fill(CGRect(x: columnX[display + 1] + shift - hairline, y: top, width: hairline, height: bottom - top))
            if shift != 0 {
                context.fill(CGRect(x: columnX[display] + shift, y: top, width: hairline, height: bottom - top))
            }
        }
        context.setFillColor(colors.gridLine)
        for row in firstRow...lastRow {
            let y = CGFloat(row + 1) * rowHeight - hairline
            context.fill(CGRect(x: area.minX, y: y, width: dataRight - area.minX, height: hairline))
        }

        if !selection.isEmpty, editor == nil, (firstRow...lastRow).contains(selection.focusRow),
           (firstColumn...lastColumn).contains(selection.focusColumn) {
            // A 1 px ring just inside the cell.
            let ring = cellRect(row: selection.focusRow, displayColumn: selection.focusColumn)
                .insetBy(dx: hairline, dy: 0).offsetBy(dx: -hairline / 2, dy: -hairline / 2)
            context.setStrokeColor(selectionActive ? colors.focus : colors.focusInactive)
            context.setLineWidth(1)
            context.stroke(ring.insetBy(dx: 0.5, dy: 0.5))
        }

        drawStats.seconds += CACurrentMediaTime() - start
        drawStats.cells += cells
        if let drawProbe {
            let probe = dragged >= 0 ? dragged : probeColumn
            if probe + 1 < columnX.count {
                drawProbe(false, table.convert(NSPoint(x: columnX[probe + 1] + (dragged >= 0 ? draggedShift : 0), y: 0), to: nil).x)
            }
        }
    }

    /// The display column being dragged by its header and how far it has moved, or (-1, 0).
    func draggedColumnShift() -> (column: Int, shift: CGFloat) {
        guard let header = table.headerView, header.draggedColumn >= 0, header.draggedColumn < displayColumns.count
        else { return (-1, 0) }
        return (header.draggedColumn, header.draggedDistance)
    }

    // MARK: Row count

    private func afterRowCountChange() {
        emptyLabel.isHidden = rowCount > 0 || dataSource == nil
        if gutter.preferredWidth != gutter.frame.width {
            needsLayout = true
        }
        gutter.needsDisplay = true
    }

    private func clampSelection() {
        guard !selection.isEmpty else { return }
        guard rowCount > 0, !displayColumns.isEmpty else {
            selection = .none
            return
        }
        let maxRow = rowCount - 1
        let maxColumn = displayColumns.count - 1
        selection.focusRow = min(selection.focusRow, maxRow)
        selection.anchorRow = min(selection.anchorRow, maxRow)
        selection.focusColumn = min(selection.focusColumn, maxColumn)
        selection.anchorColumn = min(selection.anchorColumn, maxColumn)
    }

    // MARK: Selection

    func setSelection(_ new: GridSelection, scrollToFocus: Bool) {
        let old = selection
        selection = new
        if old != new {
            // Redraw only rows whose look changed: the old and new row ranges.
            let oldRows = old.isEmpty ? nil : old.rowRange
            let newRows = new.isEmpty ? nil : new.rowRange
            if oldRows != nil || newRows != nil { redrawRows() }
            gutter.needsDisplay = true
        }
        if scrollToFocus, !new.isEmpty { scrollToCell(row: new.focusRow, displayColumn: new.focusColumn) }
        if old != new { delegate?.gridSelectionDidChange(self) }
    }

    func scrollToCell(row: Int, displayColumn: Int) {
        guard row >= 0, row < rowCount, displayColumn >= 0, displayColumn < displayColumns.count else { return }
        // The table's own methods know about the header covering the top of the clip view.
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(displayColumn)
    }

    /// Arrow keys, Tab, Page Up/Down and friends end up here.
    func moveFocus(rowBy dRow: Int, columnBy dColumn: Int, extend: Bool) {
        guard rowCount > 0, !displayColumns.isEmpty else { return }
        var new = selection.isEmpty ? GridSelection.cell(0, 0) : selection
        if selection.isEmpty {
            setSelection(new, scrollToFocus: true)
            return
        }
        new.focusRow = min(max(new.focusRow + dRow, 0), rowCount - 1)
        new.focusColumn = min(max(new.focusColumn + dColumn, 0), displayColumns.count - 1)
        if extend {
            if dColumn != 0 { new.isWholeRows = false }
        } else {
            new.anchorRow = new.focusRow
            new.anchorColumn = new.focusColumn
            new.isWholeRows = false
        }
        setSelection(new, scrollToFocus: true)
    }

    func moveFocus(toRow row: Int?, column: Int?, extend: Bool) {
        guard rowCount > 0, !displayColumns.isEmpty else { return }
        let current = selection.isEmpty ? GridSelection.cell(0, 0) : selection
        moveFocus(rowBy: (row ?? current.focusRow) - current.focusRow,
                  columnBy: (column ?? current.focusColumn) - current.focusColumn, extend: extend)
    }

    /// Tab moves right and wraps to the next row, like a spreadsheet.
    func tabFocus(forward: Bool) {
        guard !selection.isEmpty, !displayColumns.isEmpty else { return moveFocus(rowBy: 0, columnBy: 0, extend: false) }
        var row = selection.focusRow
        var column = selection.focusColumn + (forward ? 1 : -1)
        if column >= displayColumns.count {
            if row + 1 < rowCount { column = 0; row += 1 } else { column = displayColumns.count - 1 }
        } else if column < 0 {
            if row > 0 { column = displayColumns.count - 1; row -= 1 } else { column = 0 }
        }
        setSelection(.cell(row, column), scrollToFocus: true)
    }

    func clickCell(row: Int, displayColumn: Int, extend: Bool) {
        if extend, !selection.isEmpty {
            var new = selection
            new.focusRow = row
            new.focusColumn = displayColumn
            new.isWholeRows = false
            setSelection(new, scrollToFocus: false)
        } else {
            setSelection(.cell(row, displayColumn), scrollToFocus: false)
        }
    }

    /// Drag in the cells: keep the anchor, move the focus.
    func dragCell(row: Int, displayColumn: Int) {
        guard !selection.isEmpty else { return }
        var new = selection
        new.focusRow = row
        new.focusColumn = displayColumn
        setSelection(new, scrollToFocus: false)
    }

    /// Click or drag in the gutter selects whole rows.
    func selectRows(from anchor: Int, to focus: Int) {
        guard !displayColumns.isEmpty else { return }
        let lastColumn = displayColumns.count - 1
        setSelection(GridSelection(focusRow: focus, focusColumn: 0, anchorRow: anchor,
                                   anchorColumn: lastColumn, isWholeRows: true), scrollToFocus: false)
    }

    func collapseSelection() {
        guard !selection.isEmpty else { return }
        setSelection(.cell(selection.focusRow, selection.focusColumn), scrollToFocus: false)
    }

    // MARK: Actions the table and menus call

    func copySelection() {
        guard let range = selectedRange else { return NSSound.beep() }
        if delegate?.grid(self, copy: range) == true { return }
        guard let dataSource else { return }
        let text = GridCopy.tsv(range, from: dataSource)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func requestDeleteRows() {
        guard let range = selectedRange else { return NSSound.beep() }
        delegate?.grid(self, deleteRows: range.rowIndexes)
    }

    func requestSetNull() {
        guard let range = selectedRange else { return NSSound.beep() }
        delegate?.grid(self, setNullIn: range)
    }

    func handleDoubleClick(row: Int, displayColumn: Int) {
        guard let dataSource else { return }
        let column = displayColumns[displayColumn].dataIndex
        if dataSource.gridCanEdit(row: row, column: column), beginEditing(initialText: nil) { return }
        showValueViewer()
    }
}

// MARK: - NSTableView data source and delegate

extension GridView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        // No cell views: the canvas draws every cell.
        nil
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: GridRowView.reuseIdentifier, owner: nil) as? GridRowView
            ?? GridRowView()
        view.identifier = GridRowView.reuseIdentifier
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let column = tableColumn as? GridTableColumn else { return }
        endEditing(commit: true)
        delegate?.grid(self, didClickHeaderOf: column.dataIndex)
    }

    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat {
        guard column < displayColumns.count else { return Theme.Grid.defaultColumnWidth }
        let visible = table.rows(in: scrollView.contentView.documentVisibleRect)
        let rows = visible.location..<(visible.location + visible.length)
        return max(fittingWidth(for: displayColumns[column], rows: rows), Theme.Grid.minColumnWidth)
    }
}
