import AppKit
import DataArmCore

/// One table row. Draws nothing: the canvas draws the cells. A row is as wide as all columns together, and
/// AppKit re-renders the visible part of such a wide view on every sideways scroll if it draws, so it must not.
final class GridRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("GridRow")
    /// How many row views were ever made. The benchmark checks that scrolling reuses them.
    static var created = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        Self.created += 1
    }

    required init?(coder: NSCoder) {
        fatalError("GridRowView is built in code")
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var isOpaque: Bool { false }

    // The table handles every click itself; rows are only pictures.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Draws every visible cell in one pass. It sits inside the table and is moved to the visible rect on every
/// scroll, so its backing store is the size of the window, never the size of the data.
final class GridCanvasView: NSView {
    weak var grid: GridView?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        grid?.drawCanvas(self, dirtyRect: dirtyRect)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A table column that remembers which data column it shows.
final class GridTableColumn: NSTableColumn {
    let dataIndex: Int
    let resultColumn: ResultColumn
    let alignsRight: Bool
    weak var grid: GridView?

    /// NSTableView posts `columnDidResizeNotification` only when a drag on the header ends, but it sets the
    /// width on every mouse move. Telling the grid here keeps the cells moving in the same frame as the header.
    override var width: CGFloat {
        didSet { if width != oldValue { grid?.columnWidthChanged(self) } }
    }

    var gridHeaderCell: GridHeaderCell { headerCell as! GridHeaderCell }

    init(dataIndex: Int, column: ResultColumn) {
        self.dataIndex = dataIndex
        self.resultColumn = column
        switch column.kind {
        case .integer, .decimal, .float: alignsRight = true
        default: alignsRight = false
        }
        super.init(identifier: NSUserInterfaceItemIdentifier("c\(dataIndex)"))
        let cell = GridHeaderCell(column: column)
        headerCell = cell
        title = column.name
        minWidth = Theme.Grid.minColumnWidth
        maxWidth = 10_000
        resizingMask = .userResizingMask
        headerToolTip = "\(column.name) — \(column.typeName)"
    }

    required init(coder: NSCoder) {
        fatalError("GridTableColumn is built in code")
    }
}

/// Header: name, the type in small grey text beside it, a key for primary-key columns, and the sort arrow.
final class GridHeaderCell: NSTableHeaderCell {
    /// Holds everything the cell owns, behind one reference.
    /// AppKit copies cells (while a column is dragged, for example) by copying their raw bytes,
    /// which skips Swift's retain. With one reference we can add the missing retain in `copy(with:)`.
    /// Every piece of state lives here, never as a stored property of the cell itself: see `copy(with:)`.
    private final class Storage {
        let column: ResultColumn
        /// nil = not sorted on this column.
        var sortAscending: Bool?
        var isFiltered = false
        /// The mouse is over this header, or its popover is open: show the button.
        var showsButton = false
        init(column: ResultColumn) { self.column = column }
    }

    private let storage: Storage
    var column: ResultColumn { storage.column }
    var sortAscending: Bool? {
        get { storage.sortAscending }
        set { storage.sortAscending = newValue }
    }
    var isFiltered: Bool {
        get { storage.isFiltered }
        set { storage.isFiltered = newValue }
    }
    var showsButton: Bool {
        get { storage.showsButton }
        set { storage.showsButton = newValue }
    }

    /// Width kept free at the right edge for the column button, so the name never runs under it.
    static let buttonWidth: CGFloat = 18

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        if let cell = copy as? GridHeaderCell {
            // The copy points at our storage without having retained it. Balance that,
            // or the storage is freed twice when both cells go away.
            _ = Unmanaged.passUnretained(cell.storage).retain()
        }
        return copy
    }

    private static let padding: CGFloat = Theme.Grid.cellPadding
    private static let gap: CGFloat = 5
    private static let iconSize: CGFloat = 10

    private static let keyImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .medium)
        return NSImage(systemSymbolName: "key.fill", accessibilityDescription: "Primary key")?
            .withSymbolConfiguration(config)
    }()

    private static func sortImage(ascending: Bool) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        return NSImage(systemSymbolName: ascending ? "chevron.up" : "chevron.down",
                       accessibilityDescription: ascending ? "Sorted ascending" : "Sorted descending")?
            .withSymbolConfiguration(config)
    }

    init(column: ResultColumn) {
        self.storage = Storage(column: column)
        super.init(textCell: column.name)
    }

    required init(coder: NSCoder) {
        fatalError("GridHeaderCell is built in code")
    }

    private var nameAttributes: [NSAttributedString.Key: Any] {
        [.font: Theme.Fonts.gridHeader, .foregroundColor: Theme.Colors.headerText]
    }

    private var typeAttributes: [NSAttributedString.Key: Any] {
        [.font: Theme.Fonts.gridHeaderType, .foregroundColor: Theme.Colors.headerType]
    }

    private var typeLabel: String { column.typeName.lowercased() }

    /// Width that shows the icon, name, (type) and the filter and sort buttons without truncation.
    /// Mirrors `layout(in:)` exactly, so a fitted column never cuts its own name.
    var preferredWidth: CGFloat {
        var width = Self.padding
        if Theme.Grid.showsTypeIcons || column.isPrimaryKey { width += Self.typeIconWidth + 5 }
        width += (column.name as NSString).size(withAttributes: nameAttributes).width.rounded(.up)
        if Theme.Grid.showsTypesInHeader {
            width += 2 + (typeLabel as NSString).size(withAttributes: typeAttributes).width + 6
        }
        width += 4 + Self.filterWidth + 4 + Self.sortWidth + 4 + 2
        return width.rounded(.up)
    }

    private static let typeIconWidth: CGFloat = 12
    /// Funnel, gaps, sort chevrons and the right margin.
    static let trailingWidth: CGFloat = 4 + filterWidth + 4 + sortWidth + 4
    static let filterWidth: CGFloat = 14
    static let sortWidth: CGFloat = 10

    /// The kind of value, as a small SF Symbol: a key for primary keys, else by column kind.
    private static func typeSymbol(for column: ResultColumn) -> String {
        if column.isPrimaryKey { return "key.fill" }
        switch column.kind {
        case .integer, .decimal, .float, .year: return "number"
        case .bit, .boolean: return "switch.2"
        case .text, .enumeration, .set, .other: return "textformat.abc"
        case .json: return "curlybraces"
        case .date, .datetime: return "calendar"
        case .time: return "clock"
        case .binary: return "square.stack.3d.up"
        case .geometry: return "mappin.and.ellipse"
        }
    }

    private static var symbolCache: [String: NSImage] = [:]
    private static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)"
        if let hit = symbolCache[key] { return hit }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        symbolCache[key] = image
        return image
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        Theme.Colors.headerBackground.setFill()
        cellFrame.fill()
        let scale = controlView.window?.backingScaleFactor ?? 2
        let hairline = 1 / scale
        Theme.Colors.headerLine.setFill()
        // The header view also asks a header cell to paint the empty strip past the last column.
        // That strip gets the background only, not a second copy of this column's name.
        if let table = (controlView as? NSTableHeaderView)?.tableView, table.numberOfColumns > 0,
           cellFrame.minX >= table.rect(ofColumn: table.numberOfColumns - 1).maxX - 0.5 {
            return
        }
        // Full-height column separators, as in DataGrip.
        NSRect(x: cellFrame.maxX - hairline, y: cellFrame.minY, width: hairline, height: cellFrame.height).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
        if flag {
            Theme.Colors.headerPressed.setFill()
            cellFrame.fill()
            drawInterior(withFrame: cellFrame, in: controlView)
        }
    }

    /// Where each part of the header sits: type icon, name, the filter funnel right after the name (as in
    /// DataGrip), and the sort chevrons at the right edge. Long names are cut short before the funnel.
    struct Layout {
        var icon: NSRect?
        var name: NSRect
        var filter: NSRect
        var sort: NSRect
    }

    func layout(in cellFrame: NSRect) -> Layout {
        let sort = Self.sortRect(in: cellFrame)
        var x = cellFrame.minX + Self.padding
        var icon: NSRect?
        if Theme.Grid.showsTypeIcons || column.isPrimaryKey {
            icon = NSRect(x: x, y: cellFrame.midY - 6, width: Self.typeIconWidth, height: 12)
            x += Self.typeIconWidth + 5
        }
        let nameSize = (column.name as NSString).size(withAttributes: nameAttributes)
        let room = max(0, sort.minX - 4 - Self.filterWidth - 4 - x)
        let name = NSRect(x: x, y: cellFrame.minY, width: min(nameSize.width, room), height: cellFrame.height)
        let filter = NSRect(x: name.maxX + 4, y: cellFrame.minY + 2, width: Self.filterWidth, height: cellFrame.height - 4)
        return Layout(icon: icon, name: name, filter: filter, sort: sort)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let parts = layout(in: cellFrame)
        let midY = cellFrame.midY

        // Type icon (gold key for a primary key).
        if let box = parts.icon, let image = Self.symbol(Self.typeSymbol(for: column), size: column.isPrimaryKey ? 8.5 : 9) {
            let size = image.size
            let rect = NSRect(x: box.midX - size.width / 2, y: (midY - size.height / 2).rounded(), width: size.width, height: size.height)
            drawSymbol(image, in: rect, color: column.isPrimaryKey ? Theme.Colors.keyIcon : Theme.Colors.headerIcon)
        }

        // Name, capitals centred like the cells below; then the type, when asked for.
        let nameFont = Theme.Fonts.gridHeader
        let scale = controlView.window?.backingScaleFactor ?? 2
        let nameBaselineY = cellFrame.minY + Theme.Grid.baseline(for: nameFont, in: cellFrame.height, scale: scale)
        if parts.name.width > 4 {
            let nameSize = (column.name as NSString).size(withAttributes: nameAttributes)
            (column.name as NSString).draw(with: NSRect(x: parts.name.minX, y: nameBaselineY - nameFont.ascender,
                                                        width: parts.name.width, height: nameSize.height),
                                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: nameAttributes)
        }
        var filterRect = parts.filter
        if Theme.Grid.showsTypesInHeader {
            let type = typeLabel as NSString
            let typeSize = type.size(withAttributes: typeAttributes)
            let space = parts.sort.minX - 4 - Self.filterWidth - 4 - (parts.filter.minX + 2)
            if space > 16 {
                let width = min(typeSize.width, space)
                type.draw(with: NSRect(x: parts.filter.minX + 2, y: nameBaselineY - Theme.Fonts.gridHeaderType.ascender,
                                       width: width, height: typeSize.height),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: typeAttributes)
                filterRect.origin.x += width + 6
            }
        }

        guard cellFrame.width > Self.trailingWidth + 24 else { return }
        drawFunnel(in: filterRect, filled: isFiltered,
                   color: isFiltered ? Theme.Colors.accent : (showsButton ? Theme.Colors.headerText : Theme.Colors.headerIcon))
        // Sort: a sorted column shows one accent chevron (down = DESC, up = ASC); unsorted shows the dim pair.
        if let ascending = sortAscending {
            if let one = Self.symbol(ascending ? "chevron.up" : "chevron.down", size: 6.5, weight: .bold) {
                let r = NSRect(x: parts.sort.midX - one.size.width / 2, y: (midY - one.size.height / 2).rounded(),
                               width: one.size.width, height: one.size.height)
                drawSymbol(one, in: r, color: Theme.Colors.accent)
            }
        } else if let up = Self.symbol("chevron.up", size: 6.5, weight: .bold),
           let down = Self.symbol("chevron.down", size: 6.5, weight: .bold) {
            let sortRect = parts.sort
            let upRect = NSRect(x: sortRect.midX - up.size.width / 2, y: (midY - up.size.height - 0.5).rounded(),
                                width: up.size.width, height: up.size.height)
            let downRect = NSRect(x: sortRect.midX - down.size.width / 2, y: (midY + 0.5).rounded(),
                                  width: down.size.width, height: down.size.height)
            drawSymbol(up, in: upRect, color: sortAscending == true ? Theme.Colors.accent : Theme.Colors.headerIcon)
            drawSymbol(down, in: downRect, color: sortAscending == false ? Theme.Colors.accent : Theme.Colors.headerIcon)
        }
    }

    /// A small funnel, drawn (SF Symbols has none): a wide top narrowing to a short stem.
    private func drawFunnel(in rect: NSRect, filled: Bool, color: NSColor) {
        let w: CGFloat = 9, h: CGFloat = 9
        let x = (rect.midX - w / 2).rounded(), y = (rect.midY - h / 2).rounded()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: y))
        path.line(to: NSPoint(x: x + w, y: y))
        path.line(to: NSPoint(x: x + w * 0.62, y: y + h * 0.5))
        path.line(to: NSPoint(x: x + w * 0.62, y: y + h))
        path.line(to: NSPoint(x: x + w * 0.38, y: y + h * 0.82))
        path.line(to: NSPoint(x: x + w * 0.38, y: y + h * 0.5))
        path.close()
        color.set()
        path.lineWidth = 1.1
        path.lineJoinStyle = .round
        if filled { path.fill() }
        path.stroke()
    }

    /// The filter funnel inside a header cell's frame (it follows the name).
    static func buttonRect(in cellFrame: NSRect, cell: GridHeaderCell) -> NSRect {
        cell.layout(in: cellFrame).filter
    }

    /// The sort chevrons inside a header cell's frame.
    static func sortRect(in cellFrame: NSRect) -> NSRect {
        NSRect(x: cellFrame.maxX - 4 - sortWidth, y: cellFrame.minY + 2, width: sortWidth, height: cellFrame.height - 4)
    }

    private func drawSymbol(_ image: NSImage, in rect: NSRect, color: NSColor) {
        // Template symbols draw black; tint by filling through the image as a mask.
        let tinted = NSImage(size: image.size, flipped: false) { bounds in
            image.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Header view that paints its whole strip, including the space past the last column, and runs the column
/// buttons: shown on hover, a click opens the column popover, as does a right-click anywhere on a header.
/// A click elsewhere on the header still sorts, drags or resizes the way NSTableHeaderView does.
final class GridHeaderView: NSTableHeaderView, TooltipRectOwner {
    weak var grid: GridView?

    // Tooltips for the drawn icons: one rect per icon, rebuilt whenever the column layout changes.
    private var tipTexts: [String] = []
    private var tipSignature = ""
    var tooltipRectCount: Int { tipTexts.count }

    private func rebuildToolTips() {
        guard let grid, let tv = tableView else { return }
        var rects: [(NSRect, String)] = []
        for (i, c) in grid.displayColumns.enumerated() where i < tv.numberOfColumns {
            let frame = headerRect(ofColumn: i)
            let cell = c.gridHeaderCell
            let parts = cell.layout(in: frame)
            if let icon = parts.icon {
                let col = cell.column
                rects.append((icon.insetBy(dx: -2, dy: -4), col.isPrimaryKey ? "Primary key, \(col.typeName.lowercased())" : "Type: \(col.typeName.lowercased())"))
            }
            rects.append((parts.filter, "Filter this column"))
            rects.append((parts.sort, "Sort"))
        }
        let sig = rects.map { "\($0.0)\($0.1)" }.joined()
        guard sig != tipSignature else { return }
        tipSignature = sig
        removeAllToolTips()
        tipTexts = rects.map(\.1)
        for (n, r) in rects.enumerated() {
            addToolTip(r.0.intersection(bounds), owner: self, userData: UnsafeMutableRawPointer(bitPattern: n + 1))
        }
    }

    override func layout() { super.layout(); rebuildToolTips() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); rebuildToolTips() }
    override func viewWillDraw() { super.viewWillDraw(); rebuildToolTips() }

    override func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        let n = Int(bitPattern: data) - 1
        return tipTexts.indices.contains(n) ? tipTexts[n] : ""
    }
    /// Display index of the column under the mouse.
    private var hoverColumn: Int? {
        didSet { if hoverColumn != oldValue { updateButtons() } }
    }
    /// Display index of the column whose popover is open; its button stays visible.
    var popoverColumn: Int? {
        didSet { if popoverColumn != oldValue { updateButtons() } }
    }

    private func updateButtons() {
        guard let columns = grid?.displayColumns else { return }
        for (i, column) in columns.enumerated() {
            column.gridHeaderCell.showsButton = i == hoverColumn || i == popoverColumn
        }
        needsDisplay = true
    }

    /// The button's rect for a display column, in this view's coordinates.
    func buttonRect(forColumn display: Int) -> NSRect {
        guard display >= 0, display < (tableView?.numberOfColumns ?? 0) else { return .zero }
        guard let columns = grid?.displayColumns, columns.indices.contains(display) else { return .zero }
        let cell = columns[display].gridHeaderCell
        return GridHeaderCell.buttonRect(in: headerRect(ofColumn: display), cell: cell)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        let column = self.column(at: point)
        hoverColumn = column >= 0 ? column : nil
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoverColumn = nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let column = self.column(at: point)
        if column >= 0, event.clickCount == 1, let grid, column < grid.displayColumns.count {
            let frame = headerRect(ofColumn: column)
            if GridHeaderCell.buttonRect(in: frame, cell: grid.displayColumns[column].gridHeaderCell)
                .insetBy(dx: -3, dy: 0).contains(point) {
                grid.showColumnPopover(column: grid.displayColumns[column].dataIndex)
                return
            }
            if GridHeaderCell.sortRect(in: frame).insetBy(dx: -2, dy: 0).contains(point) {
                // The chevrons cycle the sort, like a click on the name.
                grid.headerSortClicked(column: grid.displayColumns[column].dataIndex)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let column = self.column(at: convert(event.locationInWindow, from: nil))
        guard column >= 0, let grid, column < grid.displayColumns.count else { return super.rightMouseDown(with: event) }
        grid.showColumnPopover(column: grid.displayColumns[column].dataIndex)
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func draw(_ dirtyRect: NSRect) {
        Theme.Colors.headerBackground.setFill()
        dirtyRect.intersection(bounds).fill()
        super.draw(dirtyRect)
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        Theme.Colors.headerLine.setFill()
        NSRect(x: dirtyRect.minX, y: bounds.maxY - hairline, width: dirtyRect.width, height: hairline).fill()
        if let grid, let probe = grid.drawProbe {
            let column = draggedColumn >= 0 ? draggedColumn : grid.probeColumn
            let shift = draggedColumn >= 0 ? draggedDistance : 0
            if column < (tableView?.numberOfColumns ?? 0) {
                probe(true, convert(NSPoint(x: headerRect(ofColumn: column).maxX + shift, y: 0), to: nil).x)
            }
        }
    }

    // While a column is dragged by its header, the header redraws on every mouse move; the cells must too,
    // in the same pass.
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        if draggedColumn >= 0 { grid?.redrawRows() }
    }

    override var needsDisplay: Bool {
        didSet { if needsDisplay, draggedColumn >= 0 { grid?.redrawRows() } }
    }
}

/// Row numbers, pinned at the left. Lives outside the scroll view so it never scrolls sideways,
/// and redraws its visible numbers when the table scrolls vertically.
final class GridGutterView: NSView {
    weak var grid: GridView?
    private var dragAnchor: Int?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private var digitWidth: CGFloat {
        ("0" as NSString).size(withAttributes: [.font: Theme.Fonts.gridGutter]).width
    }

    var preferredWidth: CGFloat {
        let count = max(grid?.rowCount ?? 0, 1)
        let digits = max(String(count).count, 2)
        return max(Theme.Grid.gutterMinWidth, (CGFloat(digits) * digitWidth + 18).rounded(.up))
    }

    /// Where the table header sits, in our coordinates. Rows draw only below it.
    private var headerBottom: CGFloat {
        guard let header = grid?.table.headerView, header.window != nil else { return Theme.Grid.headerHeight }
        return convert(header.bounds, from: header).maxY
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let grid else { return }
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        Theme.Colors.gutterBackground.setFill()
        // Views no longer clip to bounds (macOS 14 SDK), so never fill the raw dirty rect.
        dirtyRect.intersection(bounds).fill()

        let top = headerBottom
        let table = grid.table
        // We sit beside the table, not over it, so only the vertical span matters.
        let span = table.convert(bounds, from: self)
        let rows = table.rows(in: NSRect(x: 0, y: span.minY, width: 1, height: span.height))
        let selection = grid.selection
        let active = grid.isSelectionActive

        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: top, width: bounds.width, height: bounds.height - top).clip()
        let context = NSGraphicsContext.current!.cgContext
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let font = Theme.Fonts.gridGutter
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let normal: [NSAttributedString.Key: Any] = [.font: font, colorKey: Theme.Colors.gutterText.cgColor]
        let strong: [NSAttributedString.Key: Any] = [.font: font, colorKey: Theme.Colors.gutterCurrentText.cgColor]
        let scale = window?.backingScaleFactor ?? 2
        let currentRow = selection.isEmpty ? -1 : selection.focusRow

        if rows.length > 0 {
            for row in rows.location..<(rows.location + rows.length) {
                let rect = convert(table.rect(ofRow: row), from: table)
                let selected = selection.contains(row: row)
                if selected, selection.isWholeRows || !selection.isSingleCell {
                    (active ? Theme.Colors.gutterSelected : Theme.Colors.selectionFillInactive).setFill()
                    NSRect(x: 0, y: rect.minY, width: bounds.width, height: rect.height).fill()
                }
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: String(row + 1), attributes: selected || row == currentRow ? strong : normal))
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                let baseline = Theme.Grid.baseline(for: font, in: rect.height, scale: scale)
                context.textPosition = CGPoint(x: bounds.width - 9 - width, y: rect.minY + baseline)
                CTLineDraw(line, context)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        Theme.Colors.headerLine.setFill()
        NSRect(x: bounds.width - hairline, y: 0, width: hairline, height: bounds.height).fill()
        NSRect(x: 0, y: top - hairline, width: bounds.width, height: hairline).fill()
    }

    // Wheel and trackpad scrolling over the numbers scroll the grid.
    override func scrollWheel(with event: NSEvent) {
        grid?.scrollView.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard let grid else { return }
        grid.endEditing(commit: true)
        window?.makeFirstResponder(grid.table)
        let point = convert(event.locationInWindow, from: nil)
        if point.y < headerBottom {
            grid.selectAllCells()
            return
        }
        guard let row = row(at: point) else { return }
        let selection = grid.selection
        let anchor = event.modifierFlags.contains(.shift) && selection.isWholeRows ? selection.anchorRow : row
        grid.selectRows(from: anchor, to: row)

        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        var last = event
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if next.type == .leftMouseUp { break }
            if next.type == .leftMouseDragged { last = next }
            grid.table.autoscroll(with: last.withLocation(in: grid.table, x: grid.table.visibleRect.midX))
            let tablePoint = grid.table.convert(last.locationInWindow, from: nil)
            if let row = grid.row(atY: tablePoint.y, clamp: true) {
                grid.selectRows(from: anchor, to: row)
            }
        }
    }

    private func row(at point: NSPoint) -> Int? {
        guard let grid else { return nil }
        let tablePoint = grid.table.convert(point, from: self)
        return grid.row(atY: tablePoint.y, clamp: true)
    }
}

private extension NSEvent {
    /// The same drag event moved sideways into the table, so `autoscroll` only scrolls vertically.
    func withLocation(in view: NSView, x: CGFloat) -> NSEvent {
        let inView = view.convert(locationInWindow, from: nil)
        let moved = view.convert(NSPoint(x: x, y: inView.y), to: nil)
        return NSEvent.mouseEvent(with: type == .periodic ? .leftMouseDragged : type, location: moved,
                                  modifierFlags: modifierFlags, timestamp: timestamp,
                                  windowNumber: windowNumber, context: nil, eventNumber: 0,
                                  clickCount: 1, pressure: 1) ?? self
    }
}
