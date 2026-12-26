import AppKit
import DataArmCore

/// Colours the dialog needs that Theme has no token for.
enum ModifyTheme {
    static let amber = Theme.Colors.pair(0xA86A00, 0xE5B95C)
    static let added = Theme.Colors.pair(0x3E8A3E, 0x6AAB73)
    static let removed = Theme.Colors.pair(0xC94F4F, 0xF75464)
    static let keyGlyph = Theme.Colors.pair(0xC9A100, 0xF2C55C)
}

/// A rounded panel in the island colour, like the main window's sidebar and editor.
@MainActor
final class ModifyIsland: NSView {
    init(content: NSView, inset: CGFloat = 4) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        layer?.backgroundColor = Theme.Colors.islandBackground.cgColor
        layer?.borderColor = ShellTheme.Colors.hairline.cgColor
    }
    override var wantsUpdateLayer: Bool { true }
}

@MainActor
final class ModifyIconButton: NSButton {
    private let handler: () -> Void
    init(symbol: String, tip: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        image = ShellTheme.symbol(symbol, size: 14)
        imagePosition = .imageOnly
        isBordered = false
        bezelStyle = .regularSquare
        contentTintColor = ShellTheme.Colors.iconTint
        toolTip = tip
        setAccessibilityLabel(tip)
        target = self
        action = #selector(fire)
        widthAnchor.constraint(equalToConstant: 26).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// ＋ − Duplicate Move Up Move Down … ← → over the tree.
@MainActor
final class ModifyToolbar: NSStackView {
    var onAddMenu: ((NSView) -> Void)?
    private weak var model: ModifyTableModel?
    private var add: ModifyIconButton!, remove: ModifyIconButton!, duplicate: ModifyIconButton!
    private var up: ModifyIconButton!, down: ModifyIconButton!, back: ModifyIconButton!, forward: ModifyIconButton!

    init(model: ModifyTableModel) {
        self.model = model
        super.init(frame: .zero)
        add = ModifyIconButton(symbol: "plus", tip: "Add (Column, Key, Index, Foreign Key, Check)") { [weak self] in
            guard let self else { return }
            self.onAddMenu?(self.add)
        }
        remove = ModifyIconButton(symbol: "minus", tip: "Remove") { [weak model] in model?.removeSelected() }
        duplicate = ModifyIconButton(symbol: "plus.square.on.square", tip: "Duplicate") { [weak model] in model?.duplicateSelected() }
        up = ModifyIconButton(symbol: "arrow.up", tip: "Move Up") { [weak model] in model?.moveSelected(by: -1) }
        down = ModifyIconButton(symbol: "arrow.down", tip: "Move Down") { [weak model] in model?.moveSelected(by: 1) }
        back = ModifyIconButton(symbol: "arrow.left", tip: "Back") { [weak model] in model?.goBack() }
        forward = ModifyIconButton(symbol: "arrow.right", tip: "Forward") { [weak model] in model?.goForward() }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for v in [add, remove, duplicate, up, down, spacer, back, forward] as [NSView] { addArrangedSubview(v) }
        orientation = .horizontal
        spacing = 2
        edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 4, right: 4)
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func validate() {
        guard let m = model else { return }
        add.isEnabled = !m.readOnly
        remove.isEnabled = m.canRemove
        duplicate.isEnabled = m.canDuplicate
        up.isEnabled = m.canMove
        down.isEnabled = m.canMove
        back.isEnabled = m.canGoBack
        forward.isEnabled = m.canGoForward
    }
}

/// The chip above the form: the selected node's icon and name, as in DataGrip.
@MainActor
final class ModifyChip: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private weak var model: ModifyTableModel?

    init(model: ModifyTableModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let row = NSStackView(views: [icon, label])
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 26),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = Theme.Colors.pagerBackground.cgColor
        layer?.borderColor = Theme.Colors.pagerBorder.cgColor
    }

    func update() {
        guard let m = model else { return }
        let (symbol, tint, text) = ModifyTreeView.describe(m.selection, in: m)
        icon.image = ShellTheme.symbol(symbol, size: 13)
        icon.contentTintColor = tint
        label.stringValue = text
        toolTip = "Selected: \(text)"
    }
}

/// The left tree: the table, then columns, keys, foreign keys, indexes and checks with counts.
@MainActor
final class ModifyTreeView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    final class Item {
        let node: ModifyTableModel.Node?
        /// A part this edit removes: shown struck through, not selectable.
        let removedTitle: String?
        var children: [Item] = []
        init(_ node: ModifyTableModel.Node?, removed: String? = nil) { self.node = node; removedTitle = removed }
    }

    weak var model: ModifyTableModel? {
        didSet { toolbar = superview?.subviews.compactMap { $0 as? ModifyToolbar }.first }
    }
    let outline = NSOutlineView()
    private var root = Item(.table)
    private var cache: [String: Item] = [:]
    private var reloading = false
    private var toolbar: ModifyToolbar?
    private var expandedOnce = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let col = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        scroll.documentView = outline
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func item(_ key: String, _ node: ModifyTableModel.Node?, removed: String? = nil) -> Item {
        if let i = cache[key] { i.children = []; return i }
        let i = Item(node, removed: removed)
        cache[key] = i
        return i
    }

    func reload() {
        guard let m = model else { return }
        let d = m.design
        root = item("table", .table)
        func folder(_ f: ModifyTableModel.Folder, _ kids: [Item]) -> Item {
            let i = item("folder.\(f.rawValue)", .folder(f))
            i.children = kids
            return i
        }
        let keys = d.indexes.filter(\.isKey)
        root.children = [
            folder(.columns, d.columns.map { item("c.\($0.id)", .column($0.id)) } + m.removedColumns.map { item("rc.\($0)", nil, removed: $0) }),
            folder(.keys, keys.map { item("k.\($0.id)", .index($0.id, inKeys: true)) }
                   + m.removedIndexes.filter(\.isKey).map { item("rk.\($0.name)", nil, removed: $0.name) }),
            folder(.foreignKeys, d.foreignKeys.map { item("f.\($0.id)", .foreignKey($0.id)) } + m.removedForeignKeys.map { item("rf.\($0)", nil, removed: $0) }),
            folder(.indexes, d.indexes.map { item("i.\($0.id)", .index($0.id, inKeys: false)) } + m.removedIndexes.map { item("ri.\($0.name)", nil, removed: $0.name) }),
            folder(.checks, d.checks.map { item("ck.\($0.id)", .check($0.id)) } + m.removedChecks.map { item("rck.\($0)", nil, removed: $0) }),
        ]
        reloading = true
        outline.reloadData()
        if !expandedOnce {
            outline.expandItem(root)
            for f in root.children where f.node != .folder(.indexes) || d.indexes.count < 8 { outline.expandItem(f) }
            expandedOnce = true
        }
        reveal(m.selection)
        reloading = false
        (superview?.subviews.compactMap { $0 as? ModifyToolbar }.first ?? toolbar)?.validate()
        if let chip = window?.contentView.flatMap(Self.findChip) { chip.update() }
    }

    private static func findChip(_ v: NSView) -> ModifyChip? {
        if let c = v as? ModifyChip { return c }
        for s in v.subviews { if let c = findChip(s) { return c } }
        return nil
    }

    func reveal(_ node: ModifyTableModel.Node) {
        func find(_ i: Item) -> Item? {
            if i.node == node { return i }
            for c in i.children { if let f = find(c) { return f } }
            return nil
        }
        guard let target = find(root) else { return }
        if let f = root.children.first(where: { $0.children.contains { $0 === target } }) { outline.expandItem(f) }
        let row = outline.row(forItem: target)
        if row >= 0 {
            let was = reloading
            reloading = true
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
            reloading = was
        }
    }

    var rowTitles: [String] {
        (0..<outline.numberOfRows).compactMap { r in
            guard let i = outline.item(atRow: r) as? Item, let m = model else { return nil }
            if let t = i.removedTitle { return "−" + t }
            return Self.describe(i.node!, in: m).2
        }
    }

    // MARK: Data source

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? 1 : (item as! Item).children.count
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        item == nil ? root : (item as! Item).children[index]
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !(item as! Item).children.isEmpty }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as! Item).removedTitle == nil }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard !reloading, let i = outline.item(atRow: outline.selectedRow) as? Item, let node = i.node else { return }
        model?.select(node)
    }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let i = item as! Item
        let cell = o.makeView(withIdentifier: .init("cell"), owner: nil) as? ModifyTreeCell ?? ModifyTreeCell()
        cell.identifier = .init("cell")
        guard let m = model else { return cell }
        if let t = i.removedTitle {
            cell.configure(symbol: "minus.circle", tint: ModifyTheme.removed, title: NSAttributedString(string: t, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: ModifyTheme.removed,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: ModifyTheme.removed]))
            return cell
        }
        let node = i.node!
        let (symbol, tint, name) = Self.describe(node, in: m)
        let mark = Self.mark(node, in: m)
        let s = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: mark == .added ? ModifyTheme.added : ShellTheme.Colors.textPrimary])
        // The changed dot sits right after the name, so a long type cannot push it out of sight.
        if mark == .changed {
            s.append(NSAttributedString(string: " ●", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: ShellTheme.Colors.accent,
                                                                    .baselineOffset: 1]))
        }
        let detail = Self.detail(node, in: m)
        if !detail.isEmpty {
            s.append(NSAttributedString(string: "  " + detail, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: ShellTheme.Colors.textSecondary]))
        }
        cell.configure(symbol: symbol, tint: tint, title: s)
        cell.toolTip = mark == .added ? "New" : mark == .changed ? "Changed" : nil
        return cell
    }

    // MARK: Text

    static func describe(_ node: ModifyTableModel.Node, in m: ModifyTableModel) -> (String, NSColor, String) {
        let d = m.design
        switch node {
        case .table: return ("tablecells", ShellTheme.Colors.objectGlyph, d.name.isEmpty ? "new table" : d.name)
        case .folder(let f): return ("folder", ShellTheme.Colors.folderGlyph, f.rawValue)
        case .column(let id):
            let c = m.column(id)
            let pk = d.primaryKey?.parts.contains { $0.column == c?.name } == true
            return (pk ? "key.horizontal" : "rectangle.split.3x1", pk ? ModifyTheme.keyGlyph : ShellTheme.Colors.objectGlyph, c?.name ?? "")
        case .index(let id, let inKeys):
            let i = m.index(id)
            if inKeys { return (i?.kind == .primary ? "key.fill" : "key", i?.kind == .primary ? ModifyTheme.keyGlyph : ShellTheme.Colors.objectGlyph, i?.name ?? "") }
            return ("list.bullet.indent", ShellTheme.Colors.connectionGlyph, i?.name ?? "")
        case .foreignKey(let id): return ("link", ShellTheme.Colors.objectGlyph, m.foreignKey(id)?.name ?? "")
        case .check(let id): return ("checkmark.shield", ShellTheme.Colors.objectGlyph, m.check(id)?.name ?? "")
        }
    }

    static func detail(_ node: ModifyTableModel.Node, in m: ModifyTableModel) -> String {
        let d = m.design
        switch node {
        case .table: return "\(d.database) [\(m.connectionName)]"
        case .folder(let f):
            let n: Int
            switch f {
            case .columns: n = d.columns.count
            case .keys: n = d.indexes.filter(\.isKey).count
            case .foreignKeys: n = d.foreignKeys.count
            case .indexes: n = d.indexes.count
            case .checks: n = d.checks.count
            }
            return n > 0 ? "\(n)" : ""
        case .column(let id): return m.column(id).map(ModifyTableModel.summary(of:)) ?? ""
        case .index(let id, let inKeys):
            guard let i = m.index(id) else { return "" }
            return inKeys ? "(" + i.columnNames.joined(separator: ", ") + ")" : ModifyTableModel.summary(of: i)
        case .foreignKey(let id):
            guard let f = m.foreignKey(id) else { return "" }
            return "(\(f.columns.joined(separator: ", "))) → \(f.referencedTable.isEmpty ? "?" : f.referencedTable)(\(f.referencedColumns.joined(separator: ", ")))"
        case .check(let id): return m.check(id)?.expression ?? ""
        }
    }

    static func mark(_ node: ModifyTableModel.Node, in m: ModifyTableModel) -> ModifyTableModel.Mark {
        switch node {
        case .table: return m.isNew ? .none : m.tableMark
        case .folder: return .none
        case .column(let id): return m.column(id).map { m.mark(column: $0) } ?? .none
        case .index(let id, _): return m.index(id).map { m.mark(index: $0) } ?? .none
        case .foreignKey(let id): return m.foreignKey(id).map { m.mark(foreignKey: $0) } ?? .none
        case .check(let id): return m.check(id).map { m.mark(check: $0) } ?? .none
        }
    }
}

@MainActor
final class ModifyTreeCell: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    init() {
        super.init(frame: .zero)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.cell?.wraps = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [icon, label] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(symbol: String, tint: NSColor, title: NSAttributedString) {
        icon.image = ShellTheme.symbol(symbol, size: 13)
        icon.contentTintColor = tint
        label.attributedStringValue = title
    }
}
