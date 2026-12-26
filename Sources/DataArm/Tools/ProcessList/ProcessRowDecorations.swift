import AppKit

/// Draws over the grid without taking clicks: a faint tint on slow rows and a "this app" tag.
/// The grid has no per-row colour of its own, and it belongs to someone else, so this sits on top.
@MainActor
final class ProcessRowDecorations: NSView {
    /// Tint for a row, or nil.
    var tint: ((Int) -> NSColor?)?
    /// True when the row gets the "this app" tag.
    var tagged: ((Int) -> Bool)?
    /// Display position of the column that carries the tag.
    var tagColumn = Int.max

    private weak var grid: GridView?
    private var observers: [NSObjectProtocol] = []

    init(grid: GridView) {
        self.grid = grid
        super.init(frame: .zero)
        let center = NotificationCenter.default
        let redraw: (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification,
                                            object: grid.scrollView.contentView, queue: .main, using: redraw))
        observers.append(center.addObserver(forName: NSTableView.columnDidResizeNotification,
                                            object: grid.table, queue: .main, using: redraw))
        observers.append(center.addObserver(forName: NSTableView.columnDidMoveNotification,
                                            object: grid.table, queue: .main, using: redraw))
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification,
                                            object: grid.table, queue: .main, using: redraw))
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let grid, grid.rowCount > 0 else { return }
        let table = grid.table
        let clip = convert(grid.scrollView.contentView.bounds, from: grid.scrollView.contentView)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: clip).addClip()
        let range = table.rows(in: table.visibleRect)
        guard range.length > 0 else { return }
        for row in range.location..<(range.location + range.length) {
            let rect = convert(table.rect(ofRow: row), from: table)
            if let color = tint?(row) {
                color.setFill()
                NSRect(x: clip.minX, y: rect.minY, width: clip.width, height: rect.height).fill(using: .sourceOver)
            }
            if tagged?(row) == true, tagColumn < grid.displayColumns.count {
                drawTag(in: convert(grid.cellRect(row: row, displayColumn: tagColumn), from: table))
            }
        }
    }

    private func drawTag(in cell: NSRect) {
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        let text = NSAttributedString(string: "this app", attributes: [
            .font: font, .foregroundColor: NSColor.controlAccentColor,
        ])
        let size = text.size()
        let pill = NSRect(x: cell.minX + 4, y: cell.midY - (size.height + 4) / 2,
                          width: min(size.width + 12, max(cell.width - 8, 0)), height: size.height + 4)
        guard pill.width > 14 else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        text.draw(at: NSPoint(x: pill.minX + 6, y: pill.minY + 2))
    }
}
