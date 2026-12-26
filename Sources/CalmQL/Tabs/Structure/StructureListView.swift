import AppKit

/// How one cell of a structure list looks.
struct StructureCell {
    enum Style { case normal, mono, dim, monoDim, nullMark }
    var text: String
    var style: Style = .normal
    var icon: NSImage?
    var iconTint: NSColor?
    var toolTip: String?

    static func plain(_ text: String) -> StructureCell { StructureCell(text: text) }
    static func mono(_ text: String) -> StructureCell { StructureCell(text: text, style: .mono) }
    static func dim(_ text: String) -> StructureCell { StructureCell(text: text, style: .dim) }
}

struct StructureColumn {
    var id: String
    var title: String
    var width: CGFloat
    var minWidth: CGFloat = 40
    var alignment: NSTextAlignment = .left
    /// Leaves room for an icon before the text, so names line up whether or not a row has one.
    var reservesIcon = false
}

/// A small read-only list (columns, indexes, foreign keys). An `NSTableView`, because these lists are short.
@MainActor
final class StructureListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let tableView = ListTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let columns: [StructureColumn]
    private var rowCount = 0
    private var cellProvider: (Int, StructureColumn) -> StructureCell = { _, _ in .plain("") }
    private var copyProvider: (Int) -> String = { _ in "" }
    private var openHandler: ((Int) -> Void)?

    init(columns: [StructureColumn], emptyText: String) {
        self.columns = columns
        super.init(frame: .zero)

        for spec in columns {
            let c = NSTableColumn(identifier: .init(spec.id))
            c.title = spec.title
            c.width = spec.width
            c.minWidth = spec.minWidth
            c.headerCell.alignment = spec.alignment
            c.headerCell.font = .systemFont(ofSize: 11, weight: .medium)
            tableView.addTableColumn(c)
        }
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = false
        tableView.gridStyleMask = []
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.onCopy = { [weak self] in self?.copySelection() }

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        emptyLabel.stringValue = emptyText
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true
        addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setRows(count: Int, cell: @escaping (Int, StructureColumn) -> StructureCell,
                 copyText: @escaping (Int) -> String, onOpen: ((Int) -> Void)? = nil) {
        rowCount = count
        cellProvider = cell
        copyProvider = copyText
        openHandler = onOpen
        tableView.reloadData()
        emptyLabel.isHidden = count > 0
        scroll.isHidden = count == 0
    }

    func focus() { window?.makeFirstResponder(tableView) }

    var selectedRows: [Int] { tableView.selectedRowIndexes.sorted() }

    /// Names (or whatever `copyText` gives) of the selected rows, one per line. ⌘C.
    func copySelection() {
        let rows = selectedRows
        guard !rows.isEmpty else { return }
        let text = rows.map(copyProvider).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func selectRow(_ row: Int) {
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < rowCount else { return }
        openHandler?(row)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, let spec = columns.first(where: { $0.id == id.rawValue }) else { return nil }
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? StructureCellView)
            ?? StructureCellView(identifier: id, reservesIcon: spec.reservesIcon, alignment: spec.alignment)
        cell.configure(cellProvider(row, spec))
        return cell
    }
}

private final class ListTableView: NSTableView {
    var onCopy: (() -> Void)?

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

private final class StructureCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let reservesIcon: Bool

    init(identifier: NSUserInterfaceItemIdentifier, reservesIcon: Bool, alignment: NSTextAlignment) {
        self.reservesIcon = reservesIcon
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.alignment = alignment
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        var constraints = [
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if reservesIcon {
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyDown
            addSubview(icon)
            imageView = icon
            constraints += [
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14),
                icon.heightAnchor.constraint(equalToConstant: 14),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            ]
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ cell: StructureCell) {
        label.stringValue = cell.text
        toolTip = cell.toolTip ?? (cell.text.count > 18 ? cell.text : nil)
        switch cell.style {
        case .normal:
            label.font = .systemFont(ofSize: 13)
            label.textColor = .labelColor
        case .mono:
            label.font = Theme.Fonts.cell
            label.textColor = .labelColor
        case .dim:
            label.font = .systemFont(ofSize: 13)
            label.textColor = .secondaryLabelColor
        case .monoDim:
            label.font = Theme.Fonts.cell
            label.textColor = .secondaryLabelColor
        case .nullMark:
            label.font = Theme.Fonts.cellItalic
            label.textColor = Theme.Colors.nullText
        }
        if reservesIcon {
            icon.image = cell.icon
            icon.contentTintColor = cell.iconTint
        }
    }
}
