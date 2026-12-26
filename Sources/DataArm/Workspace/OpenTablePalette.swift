import AppKit
import DataArmCore

/// ⌘P: a floating search box over the workspace window. Type to filter every table and view of the
/// current database (`db.table` reaches another database), arrows move, Return opens, Esc closes.
@MainActor
final class OpenTablePalette: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry {
        let table: TableSummary
        let name: FuzzyText
        let qualified: FuzzyText
        let connection: UUID
        let connectionName: String
    }

    /// One connected connection's schema. The first is the active connection: it ranks first.
    struct Source {
        let id: UUID
        let name: String
        let model: SchemaModel
    }

    private struct Row {
        let entry: Entry
        let positions: [Int]
    }

    private let sources: () -> [Source]
    private var current: [Source] = []
    /// The active connection's schema; `db.` lookups go here.
    private var model: SchemaModel { current[0].model }
    private let recents: () -> [String]
    private let onOpen: (TableSummary, UUID) -> Void
    private weak var parent: NSWindow?

    private var panel: PalettePanel?
    private let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var scrollHeight: NSLayoutConstraint!
    private var entries: [Entry] = []
    private var rows: [Row] = []
    private var otherDatabase: String?
    private var lookupTask: Task<Void, Never>?

    private let width: CGFloat = 560
    private let rowHeight: CGFloat = 32
    private let maxVisibleRows = 8

    init(sources: @escaping () -> [Source], recents: @escaping () -> [String], onOpen: @escaping (TableSummary, UUID) -> Void) {
        self.sources = sources
        self.recents = recents
        self.onOpen = onOpen
    }

    var isShown: Bool { panel?.isVisible ?? false }

    func show(over window: NSWindow) {
        if isShown { bringForward(); return }
        parent = window
        current = sources()
        guard !current.isEmpty else { NSSound.beep(); return }
        entries = allEntries()
        otherDatabase = nil
        // Search every database of every connected connection: the ones not read yet join as they arrive.
        for s in current { s.model.loadAllInBackground() }
        if loadObserver == nil {
            loadObserver = NotificationCenter.default.addObserver(forName: .schemaModelDidChange, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.isShown, note.userInfo?["database"] != nil,
                          self.current.contains(where: { $0.model === note.object as AnyObject }) else { return }
                    self.entries = self.allEntries()
                    self.refilter()
                }
            }
        }
        buildPanel()
        field.stringValue = ""
        refilter()
        position(over: window)
        resize()
        window.addChildWindow(panel!, ordered: .above)
        bringForward()
        panel?.makeFirstResponder(field)
    }

    /// The panel is a child window, so in a quiet run it is already on screen with its hidden parent.
    private func bringForward() {
        if !QuietRun.isOn { panel?.makeKeyAndOrderFront(nil) }
    }

    func close() {
        lookupTask?.cancel()
        if let o = loadObserver { NotificationCenter.default.removeObserver(o) }
        loadObserver = nil
        guard let panel else { return }
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
        parent?.makeKey()
    }

    private func allEntries() -> [Entry] {
        current.flatMap { s in Self.entries(for: s.model.loadedTables, connection: s.id, name: s.name) }
    }

    private static func entries(for tables: [TableSummary], connection: UUID, name: String) -> [Entry] {
        tables.map { Entry(table: $0, name: FuzzyText($0.name), qualified: FuzzyText("\($0.database).\($0.name)"),
                           connection: connection, connectionName: name) }
    }

    // MARK: Panel

    private func buildPanel() {
        let panel = PalettePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        QuietRun.hide(panel)
        panel.isReleasedWhenClosed = false
        panel.onResign = { [weak self] in
            self?.close()
        }
        panel.setAccessibilityLabel("Open Table")

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.contentView = effect

        let glass = NSImageView(image: ShellTheme.symbol("magnifyingglass", size: 16, weight: .regular, description: "Search") ?? NSImage())
        glass.contentTintColor = .tertiaryLabelColor
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20, weight: .light)
        field.placeholderString = "Open table…"
        field.delegate = self
        field.setAccessibilityLabel("Table name")
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        let line = NSBox()
        line.boxType = .separator

        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = rowHeight
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.refusesFirstResponder = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center

        for v in [glass, field, line, scroll, emptyLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(v)
        }
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            glass.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            glass.widthAnchor.constraint(equalToConstant: 20),
            field.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            field.heightAnchor.constraint(equalToConstant: 30),
            line.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -6),
            scrollHeight,
            emptyLabel.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14),
            emptyLabel.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            emptyLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
        ])
        self.panel = panel
    }

    private var totalHeight: CGFloat {
        let list = rows.isEmpty ? 40 : CGFloat(min(rows.count, maxVisibleRows)) * rowHeight + 8
        return 14 + 30 + 12 + 1 + 4 + list + (rows.isEmpty ? 0 : 6)
    }

    private var topY: CGFloat?

    private func position(over window: NSWindow) {
        guard let panel else { return }
        let frame = window.frame
        let height = totalHeight
        let top = frame.maxY - max(70, frame.height * 0.14)
        topY = top
        panel.setFrame(NSRect(x: frame.midX - width / 2, y: top - height, width: width, height: height), display: true)
    }

    private func resize() {
        scrollHeight.constant = rows.isEmpty ? 0 : CGFloat(min(rows.count, maxVisibleRows)) * rowHeight + 8
        guard let panel, let topY else { return }
        let height = totalHeight
        var f = panel.frame
        f.size.height = height
        f.origin.y = topY - height
        panel.setFrame(f, display: true)
    }

    // MARK: Filtering

    func controlTextDidChange(_ obj: Notification) { refilter() }

    private func refilter() {
        var query = field.stringValue.trimmingCharacters(in: .whitespaces)
        var pool = entries
        var useQualifiedName = false
        lookupTask?.cancel()

        if let dot = query.firstIndex(of: ".") {
            let dbPart = String(query[..<dot])
            let rest = String(query[query.index(after: dot)...])
            if let db = model.databases.first(where: { $0.caseInsensitiveCompare(dbPart) == .orderedSame }) {
                query = rest
                if model.contents(of: db)?.state == .loaded {
                    pool = entries.filter { $0.table.database == db && $0.connection == self.current[0].id }
                } else if otherDatabase == db {
                    pool = otherEntries
                } else {
                    pool = []
                    lookupTask = Task { [weak self] in
                        guard let self else { return }
                        let tables = await self.model.tables(inOther: db)
                        guard !Task.isCancelled else { return }
                        self.otherEntries = Self.entries(for: tables, connection: self.current[0].id, name: self.current[0].name)
                        self.otherDatabase = db
                        self.refilter()
                    }
                }
            } else {
                // `sh.cust` before the database is known: match the whole text against "db.table".
                useQualifiedName = true
            }
        }

        if query.isEmpty {
            let recent = recents()
            let rank = Dictionary(uniqueKeysWithValues: recent.enumerated().map { ($1, $0) })
            let sorted = pool.sorted { a, b in
                switch (rank[a.table.id], rank[b.table.id]) {
                case let (x?, y?): return x < y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return a.table.name.localizedStandardCompare(b.table.name) == .orderedAscending
                }
            }
            rows = sorted.prefix(60).map { Row(entry: $0, positions: []) }
        } else {
            let hits = Fuzzy.filter(query, pool, text: { useQualifiedName ? $0.qualified : $0.name }, limit: 60)
            rows = hits.map { Row(entry: $0.item, positions: useQualifiedName ? [] : $0.match.positions) }
        }
        table.reloadData()
        if !rows.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        emptyLabel.stringValue = entries.isEmpty && model.state == .loaded ? "No tables loaded yet."
            : (rows.isEmpty ? "No matching tables" : "")
        emptyLabel.isHidden = !rows.isEmpty
        resize()
    }

    private var otherEntries: [Entry] = []
    private var loadObserver: NSObjectProtocol?

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): openSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): close(); return true
        default: return false
        }
    }

    private func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let next = min(max(table.selectedRow + delta, 0), rows.count - 1)
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    private func openSelected() {
        let row = table.selectedRow
        guard row >= 0, row < rows.count else { return }
        let e = rows[row].entry
        close()
        onOpen(e.table, e.connection)
    }

    @objc private func rowClicked() {
        if table.clickedRow >= 0 { openSelected() }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: PaletteCell.reuse, owner: self) as? PaletteCell ?? PaletteCell()
        cell.identifier = PaletteCell.reuse
        let r = rows[row]
        let t = r.entry.table
        let foreign = r.entry.connection != current.first?.id
        cell.configure(table: t, positions: r.positions, showDatabase: foreign || t.database != model.currentDatabase,
                       connection: current.count > 1 ? r.entry.connectionName : nil)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        PaletteRowView()
    }
}

private final class PalettePanel: NSPanel {
    var onResign: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResign?()
    }
    override func cancelOperation(_ sender: Any?) { onResign?() }
}

private final class PaletteRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6)
        NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
        path.fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { isSelected ? .emphasized : .normal }
}

private final class PaletteCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("palette.cell")
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11)
        detail.alignment = .right
        for v in [icon, name, detail] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        imageView = icon
        textField = name
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 8),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let emphasized = backgroundStyle == .emphasized
            icon.contentTintColor = emphasized ? .white : .secondaryLabelColor
            name.textColor = emphasized ? .white : .labelColor
            detail.textColor = emphasized ? NSColor.white.withAlphaComponent(0.75) : .tertiaryLabelColor
        }
    }

    /// `connection › db.table` when several connections are connected.
    func configure(table: TableSummary, positions: [Int], showDatabase: Bool, connection: String? = nil) {
        icon.image = ShellTheme.symbol(table.kind == .view ? "eye" : "tablecells", size: 13)
        let prefix = connection.map { "\($0) › " } ?? ""
        let text = prefix + (showDatabase ? "\(table.database).\(table.name)" : table.name)
        let attributed = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
        if text.utf8.count == text.utf16.count {
            let offset = prefix.utf16.count + (showDatabase ? table.database.utf16.count + 1 : 0)
            for p in positions where p + offset < text.utf16.count {
                attributed.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .bold),
                                        range: NSRange(location: p + offset, length: 1))
            }
        }
        name.attributedStringValue = attributed
        var parts: [String] = []
        if table.kind == .view { parts.append("view") }
        if let rows = ShellTheme.estimatedRows(table.estimatedRows), table.kind == .table { parts.append(rows) }
        detail.stringValue = parts.joined(separator: "  ")
        // The attributed string above set colours; re-apply for the current row state.
        let emphasized = backgroundStyle == .emphasized
        name.textColor = emphasized ? .white : .labelColor
        detail.textColor = emphasized ? NSColor.white.withAlphaComponent(0.75) : .tertiaryLabelColor
        icon.contentTintColor = emphasized ? .white : .secondaryLabelColor
    }
}
