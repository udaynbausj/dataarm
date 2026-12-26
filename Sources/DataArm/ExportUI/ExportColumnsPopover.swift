import AppKit
import DataArmCore

/// A list of columns with tick boxes. Used for "which columns to write" (drag to reorder)
/// and "which columns are the key" for SQL UPDATE (no reordering).
@MainActor
final class ExportColumnsPopover: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let dragType = NSPasteboard.PasteboardType("io.github.udaynbausj.dataarm.export.column")

    private var items: [ExportColumnItem]
    private let reorderable: Bool
    private let heading: String
    private let tableView = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    var onChange: (([ExportColumnItem]) -> Void)?

    init(items: [ExportColumnItem], reorderable: Bool, heading: String) {
        self.items = items
        self.reorderable = reorderable
        self.heading = heading
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 340))

        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor

        let column = NSTableColumn(identifier: .init("column"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.style = .plain
        tableView.intercellSpacing = .zero
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsMultipleSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .none
        if reorderable {
            tableView.registerForDraggedTypes([Self.dragType])
            tableView.draggingDestinationFeedbackStyle = .gap
        }
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let all = NSButton(title: "Select All", target: self, action: #selector(tickAll))
        let none = NSButton(title: "Select None", target: self, action: #selector(tickNone))
        for b in [all, none] {
            b.bezelStyle = .rounded
            b.controlSize = .small
        }
        let hint = NSTextField(labelWithString: reorderable ? "Drag to reorder" : "")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        let footer = NSStackView(views: [all, none, NSView(), hint])
        footer.orientation = .horizontal
        footer.spacing = 6

        let header = NSStackView(views: [title, NSView(), summary])
        header.orientation = .horizontal
        for v in [header, scroll, footer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m: CGFloat = 12
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
        ])
        view = root
        updateSummary()
    }

    private func changed() {
        updateSummary()
        onChange?(items)
    }

    private func updateSummary() {
        summary.stringValue = "\(items.filter(\.ticked).count) of \(items.count)"
    }

    @objc private func tickAll() { setAll(true) }
    @objc private func tickNone() { setAll(false) }

    private func setAll(_ on: Bool) {
        for i in items.indices { items[i].ticked = on }
        tableView.reloadData()
        changed()
    }

    @objc private func toggled(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard row >= 0 else { return }
        items[row].ticked = sender.state == .on
        changed()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        let cell = NSTableCellView()
        let check = NSButton(checkboxWithTitle: item.name, target: self, action: #selector(toggled(_:)))
        check.state = item.ticked ? .on : .off
        check.font = .systemFont(ofSize: 13)
        check.lineBreakMode = .byTruncatingTail
        let type = NSTextField(labelWithString: item.isGenerated ? "generated" : item.typeName)
        type.font = .systemFont(ofSize: 11)
        type.textColor = .tertiaryLabelColor
        type.lineBreakMode = .byTruncatingTail
        type.alignment = .right
        for v in [check, type] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        check.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        type.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            check.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            type.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            type.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            type.leadingAnchor.constraint(greaterThanOrEqualTo: check.trailingAnchor, constant: 8),
            type.widthAnchor.constraint(lessThanOrEqualToConstant: 110),
        ])
        return cell
    }

    // MARK: Reordering

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard reorderable else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.dragType)
        return item
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard reorderable else { return [] }
        if dropOperation == .on { tableView.setDropRow(row, dropOperation: .above) }
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let text = info.draggingPasteboard.string(forType: Self.dragType), let from = Int(text),
              items.indices.contains(from) else { return false }
        let moved = items.remove(at: from)
        let target = from < row ? row - 1 : row
        items.insert(moved, at: min(max(target, 0), items.count))
        tableView.reloadData()
        changed()
        return true
    }
}
