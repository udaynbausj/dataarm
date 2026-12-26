import AppKit
import DataArmCore

// MARK: - Grid data

/// Rows of one result for the grid. The rows are the ones `run` returned; nothing is copied.
/// Filtering and sorting keep an index list instead of moving rows.
@MainActor
final class ResultGridSource: GridDataSource {
    let result: StatementResult
    let kinds: [ColumnKind]
    /// Display row to result row. Nil means every row in the server's order.
    var order: [Int]?
    /// The column filters, search and sort the person chose. `order` is worked out from it off the main thread.
    var spec = ResultFiltering.Spec()
    var sortColumn: Int? { spec.sortColumn }
    var sortAscending: Bool { spec.sortAscending }

    init(result: StatementResult) {
        self.result = result
        kinds = result.columns.map(\.kind)
    }

    var gridColumns: [ResultColumn] { result.columns }
    var gridRowCount: Int { order?.count ?? result.rows.count }

    func gridCell(row: Int, column: Int) -> CellValue {
        let r = order.map { $0[row] } ?? row
        let values = result.rows[r]
        return column < values.count ? values[column] : .null
    }

    func gridCellState(row: Int, column: Int) -> GridCellState { .normal }
    func gridCanEdit(row: Int, column: Int) -> Bool { false }

    /// Rows `range.rows` (display order) with only the columns in `range.columns`.
    func slice(_ range: GridRange) -> (columns: [ResultColumn], rows: [Row]) {
        let cols = range.columns.map { result.columns[$0] }
        var rows: [Row] = []
        rows.reserveCapacity(range.rows.count)
        for r in range.rows { rows.append(range.columns.map { gridCell(row: r, column: $0) }) }
        return (cols, rows)
    }

    /// The order for sorting by `column`. Numbers sort as numbers for numeric columns; NULL is always last.
    /// Runs off the main thread: 50,000 rows take a few tens of milliseconds.
    nonisolated static func sortedOrder(rows: [Row], column: Int, ascending: Bool, numeric: Bool) -> [Int] {
        enum Key { case null, number(Double), text(String) }
        var keys: [Key] = []
        keys.reserveCapacity(rows.count)
        for row in rows {
            let v = column < row.count ? row[column] : .null
            switch v {
            case .null: keys.append(.null)
            case .text(let s):
                if numeric, let d = Double(s) { keys.append(.number(d)) } else { keys.append(.text(s)) }
            case .bytes(let d): keys.append(.text(d.map { String(format: "%02x", $0) }.joined()))
            }
        }
        func less(_ a: Key, _ b: Key) -> Bool? {
            switch (a, b) {
            case (.number(let x), .number(let y)): return x == y ? nil : x < y
            case (.text(let x), .text(let y)): return x == y ? nil : x < y
            case (.number, .text): return true
            case (.text, .number): return false
            default: return nil
            }
        }
        return Array(rows.indices).sorted { i, j in
            let a = keys[i], b = keys[j]
            switch (a, b) {
            case (.null, .null): return i < j
            case (.null, _): return false
            case (_, .null): return true
            default:
                guard let l = less(a, b) else { return i < j }
                return ascending ? l : !l
            }
        }
    }

    static func isNumeric(_ kind: ColumnKind) -> Bool {
        switch kind {
        case .integer, .decimal, .float, .bit, .year, .boolean: return true
        default: return false
        }
    }
}

// MARK: - Naming

enum ResultNaming {
    /// The table a result came from when all its columns share one; else a short name from the SQL.
    static func name(of result: StatementResult) -> String {
        let tables = Set(result.columns.map(\.sourceTable).filter { !$0.isEmpty })
        if tables.count == 1, let t = tables.first { return t }
        if let t = QuerySafety.target(of: result.sql)?.name { return t }
        let units = Array(result.sql.utf16)
        let toks = SQLTokenizer.tokenize(utf16: units).filter { $0.kind != .comment }
        if let from = toks.firstIndex(where: {
            String(decoding: units[$0.range.location..<$0.range.upperBound], as: UTF16.self).uppercased() == "FROM"
        }), from + 1 < toks.count, [.identifier, .quotedIdentifier].contains(toks[from + 1].kind) {
            return String(decoding: units[toks[from + 1].range.location..<toks[from + 1].range.upperBound], as: UTF16.self)
                .replacingOccurrences(of: "`", with: "")
        }
        return "result"
    }

    /// Text of the strip button: "1 orders · 1,000 rows", "2 OK · 3 affected", "3 ✕ error".
    static func stripTitle(_ item: QueryResultItem) -> String {
        switch item.outcome {
        case .rows(let r): return "\(item.number) \(name(of: r)) · \(QueryFormat.rows(r.rows.count))"
        case .done(let r): return r.affectedRows > 0 ? "\(item.number) OK · \(QueryFormat.count(r.affectedRows)) affected" : "\(item.number) OK"
        case .failed: return "\(item.number) ✕ error"
        case .cancelled: return "\(item.number) cancelled"
        }
    }
}

/// A 1px separator line in the system separator colour.
final class HairlineView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.separatorColor.cgColor }
    }
}

// MARK: - Limit banner

/// "Showing the first 50,000 rows. Export to get everything." Quiet, not a warning.
@MainActor
final class LimitBannerView: NSView {
    var onExport: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let icon = NSImageView(image: ShellTheme.symbol("info.circle", size: 12, description: "Note") ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let button = NSButton(title: "Export…", target: self, action: #selector(export))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        let line = HairlineView()
        for v in [icon, label, button, line] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.m),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: ShellTheme.Spacing.s),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(limit: Int) {
        label.stringValue = "Showing the first \(QueryFormat.count(limit)) rows. Export to get everything."
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.dynamic(light: NSColor.controlAccentColor.withAlphaComponent(0.06),
                                                          dark: NSColor.controlAccentColor.withAlphaComponent(0.10)).cgColor
        }
    }

    @objc private func export() { onExport?() }
}

// MARK: - Result notes

/// Quiet lines over a result, one per note: reads inside an open transaction, a reopened connection.
/// Same look as the row-limit banner; hidden when there is nothing to say.
@MainActor
final class ResultNotesView: NSView {
    private let stack = NSStackView()
    private(set) var texts: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        let line = HairlineView()
        for v in [stack, line] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        isHidden = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("Notes")
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ notes: [String]) {
        texts = notes
        isHidden = notes.isEmpty
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        for note in notes {
            let icon = NSImageView(image: ShellTheme.symbol("info.circle", size: 12, description: "Note") ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            let label = NSTextField(labelWithString: note)
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = note
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [icon, label])
            row.spacing = 6
            row.edgeInsets = NSEdgeInsets(top: 0, left: ShellTheme.Spacing.m, bottom: 0, right: ShellTheme.Spacing.m)
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 26).isActive = true
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.dynamic(light: NSColor.controlAccentColor.withAlphaComponent(0.06),
                                                          dark: NSColor.controlAccentColor.withAlphaComponent(0.10)).cgColor
        }
    }
}

// MARK: - Messages

/// What a statement without rows did, an error, a cancel, a block, or the hints before the first run.
@MainActor
final class QueryMessageView: NSView {
    enum Style { case ok, error, cancelled, blocked, empty, running }

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let sql = NSTextField(wrappingLabelWithString: "")
    private let hints = NSGridView()
    private let spinner = NSProgressIndicator()
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        title.font = .systemFont(ofSize: 15, weight: .medium)
        title.textColor = .labelColor
        title.isSelectable = true
        message.font = .systemFont(ofSize: 12.5)
        message.textColor = .labelColor
        message.isSelectable = true
        message.maximumNumberOfLines = 12
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.isSelectable = true
        sql.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        sql.textColor = .tertiaryLabelColor
        sql.maximumNumberOfLines = 3
        sql.lineBreakMode = .byTruncatingTail
        sql.isSelectable = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        for (key, text) in [("⌘↩", "Run the statement at the caret"), ("⇧⌘↩", "Run everything (or the selection)"),
                            ("⌘.", "Stop"), ("⌃⌘H", "History and Favourites")] {
            let k = NSTextField(labelWithString: key)
            k.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
            k.textColor = .secondaryLabelColor
            k.alignment = .right
            let t = NSTextField(labelWithString: text)
            t.font = .systemFont(ofSize: 12)
            t.textColor = .tertiaryLabelColor
            hints.addRow(with: [k, t])
        }
        hints.columnSpacing = 10
        hints.rowSpacing = 6
        hints.column(at: 0).xPlacement = .trailing

        let head = NSStackView(views: [icon, spinner, title])
        head.orientation = .horizontal
        head.spacing = 8
        head.alignment = .centerY
        stack.setViews([head, message, detail, sql, hints], in: .top)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(10, after: head)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for f in [message, detail, sql] {
            f.preferredMaxLayoutWidth = 620
            f.widthAnchor.constraint(lessThanOrEqualToConstant: 620).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.xl),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -ShellTheme.Spacing.xl),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Spacing.xl),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // Same ground as the grid, so switching between a grid and a message does not change the colour.
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }
    }

    func show(_ style: Style, title t: String, message m: String? = nil, detail d: String? = nil, sql s: String? = nil) {
        let (symbol, tint): (String?, NSColor) = {
            switch style {
            case .ok: return ("checkmark.circle.fill", .systemGreen)
            case .error: return ("xmark.octagon.fill", .systemRed)
            case .cancelled: return ("stop.circle", .secondaryLabelColor)
            case .blocked: return ("lock.fill", .systemOrange)
            case .empty: return (nil, .secondaryLabelColor)
            case .running: return (nil, .secondaryLabelColor)
            }
        }()
        icon.image = symbol.flatMap { ShellTheme.symbol($0, size: 17, weight: .medium, description: t) }
        icon.contentTintColor = tint
        icon.isHidden = symbol == nil
        spinner.isHidden = style != .running
        if style == .running { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        title.stringValue = t
        title.textColor = style == .empty || style == .running ? .secondaryLabelColor : .labelColor
        message.stringValue = m ?? ""
        message.isHidden = (m ?? "").isEmpty
        detail.stringValue = d ?? ""
        detail.isHidden = (d ?? "").isEmpty
        let shown = s.map { Self.compact($0) } ?? ""
        sql.stringValue = shown
        sql.isHidden = shown.isEmpty
        hints.isHidden = style != .empty
        setAccessibilityLabel([t, m, d].compactMap { $0 }.joined(separator: ". "))
    }

    /// The statement on at most three lines, for context.
    private static func compact(_ s: String) -> String {
        let lines = s.split(separator: "\n", omittingEmptySubsequences: true).prefix(3)
        var out = lines.joined(separator: "\n")
        if out.count > 400 { out = String(out.prefix(399)) + "…" }
        return out
    }
}
