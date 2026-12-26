import AppKit
import DataArmCore

/// Rows for a read-only grid.
@MainActor
final class WidgetGridSource: GridDataSource {
    var gridColumns: [ResultColumn] = []
    var rows: [Row] = []
    var gridRowCount: Int { rows.count }
    func gridCell(row: Int, column: Int) -> CellValue {
        guard rows.indices.contains(row), rows[row].indices.contains(column) else { return .null }
        return rows[row][column]
    }
    func gridCellState(row: Int, column: Int) -> GridCellState { .normal }
    func gridCanEdit(row: Int, column: Int) -> Bool { false }
}

/// One big number with a small line under it and a quiet up/down change.
@MainActor
final class ScoreboardView: NSView {
    private let number = NSTextField(labelWithString: "—")
    private let detail = NSTextField(labelWithString: "")
    private let delta = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        number.font = .monospacedDigitSystemFont(ofSize: 38, weight: .semibold)
        number.textColor = .labelColor
        number.lineBreakMode = .byTruncatingTail
        number.alignment = .left
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        delta.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        delta.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [number, delta, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -2),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `previous` is the number before the latest refresh, for the change line.
    func show(columns: [ResultColumn], rows: [Row], mapping: WidgetMapping, previous: Double?) {
        guard let row = rows.first, !columns.isEmpty else {
            number.stringValue = "—"
            detail.stringValue = ""
            delta.stringValue = ""
            return
        }
        func index(_ name: String?) -> Int? { name.flatMap { n in columns.firstIndex { $0.name == n } } }
        let scoreIndex = index(mapping.score) ?? 0
        var text = "—"
        var value: Double?
        if scoreIndex < row.count {
            switch row[scoreIndex] {
            case .null: text = "—"
            case .bytes: text = "binary"
            case .text(let s):
                if let v = ChartData.number(s) { value = v; text = Self.format(v) } else { text = s }
            }
        }
        number.stringValue = text
        if let i = index(mapping.detail), i < row.count, case .text(let d) = row[i] { detail.stringValue = d } else { detail.stringValue = "" }
        if let value, let previous, value != previous {
            let d = value - previous
            let up = d > 0
            delta.stringValue = (up ? "▲ " : "▼ ") + Self.format(abs(d))
            delta.textColor = .secondaryLabelColor
        } else {
            delta.stringValue = ""
        }
        delta.isHidden = delta.stringValue.isEmpty
        fitNumber()
    }

    override func layout() {
        super.layout()
        fitNumber()
    }

    /// The biggest size at which the number fits the card, so "300,000" is never cut to "3,00…".
    private func fitNumber() {
        let available = bounds.width - 28
        guard available > 0 else { return }
        var size = min(38, max(bounds.height * 0.42, 20))
        while size > 16 {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            if (number.stringValue as NSString).size(withAttributes: [.font: font]).width <= available { break }
            size -= 2
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        if number.font != font { number.font = font }
    }

    /// Whole numbers with grouping; others with at most two decimals.
    static func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return v.formatted(.number.grouping(.automatic).precision(.fractionLength(0))) }
        return v.formatted(.number.grouping(.automatic).precision(.fractionLength(0...2)))
    }
}

/// Shows a result the way a widget kind wants it: grid, big number, or chart. Used by board cards, the widget
/// editor preview and `ResultChartView`.
@MainActor
final class WidgetContentView: NSView {
    private let grid = GridView(frame: .zero)
    private let source = WidgetGridSource()
    private let scoreboard = ScoreboardView()
    private let chart = ChartHostView()
    private var kind: WidgetKind?
    private var current: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        grid.dataSource = source
        grid.emptyMessage = "No rows"
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The board scrolled. A grid only paints the part of itself that is on screen, and it learns about its own
    /// scrolling but not about its card moving under an outer scroll view, so it is told here.
    func outerScrollChanged() {
        guard kind == .table else { return }
        grid.positionCanvas()
        grid.gutter.needsDisplay = true
    }

    func debugDescribe() -> String {
        "content \(frame) grid \(grid.frame) scroll \(grid.scrollView.frame) clip \(grid.scrollView.contentView.frame) table \(grid.table.frame) visible \(grid.table.visibleRect) canvas \(grid.canvas.frame) rows \(grid.rowCount)"
    }

    override func layout() {
        super.layout()
        // The grid paints only what was visible when it last drew; a card that was resized needs a repaint.
        if kind == .table {
            grid.layoutSubtreeIfNeeded()
            grid.positionCanvas()
        }
    }

    func show(kind: WidgetKind, columns: [ResultColumn], rows: [Row], mapping: WidgetMapping, previousScore: Double? = nil) {
        if kind != self.kind || current == nil {
            self.kind = kind
            let view: NSView
            switch kind {
            case .table: view = grid
            case .scoreboard: view = scoreboard
            default: view = chart
            }
            if current !== view {
                current?.removeFromSuperview()
                current = view
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view)
            }
        }
        switch kind {
        case .table:
            source.gridColumns = columns
            source.rows = rows
            grid.reloadData()
        case .scoreboard:
            scoreboard.show(columns: columns, rows: rows, mapping: mapping, previous: previousScore)
        default:
            chart.show(kind: kind, columns: columns, rows: rows, mapping: mapping)
        }
    }
}
