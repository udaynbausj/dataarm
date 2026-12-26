import AppKit
import DataArmCore

/// The condition builder under the WHERE row: [column] [operator] [value] [−] [+], joined by AND.
/// It writes SQL into the WHERE field when applied; the WHERE field is what is sent.
/// It keeps a draft; nothing is sent until Return or Apply.
@MainActor
final class FilterBarView: NSView, NSTextFieldDelegate {
    /// The builder's rows, to be turned into WHERE text.
    var onApply: (([FilterRow]) -> Void)?
    /// Esc in a field: give the keyboard back to the grid.
    var onEscape: (() -> Void)?
    /// Tab out of the last field: go to the grid.
    var onTabOut: (() -> Void)?

    private(set) var rows: [FilterRow] = []
    private var columnNames: [String] = []
    private var kinds: [String: ColumnKind] = [:]

    private let rowsStack = NSStackView()
    private let note = TableChrome.label("", size: 11, color: Theme.Colors.secondaryText)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let applyButton = NSButton(title: "Apply", target: nil, action: nil)
    private var valueFields: [NSTextField] = []

    private static let rowHeight: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        let fill = ColorView(Theme.Colors.queryFieldBackground)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 6
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.toolTip = "Remove these conditions from the WHERE text"
        applyButton.bezelStyle = .rounded
        applyButton.controlSize = .small
        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        applyButton.toolTip = "Write these conditions into WHERE and apply (Return)"
        note.isHidden = true

        let controls = NSStackView(views: [note, clearButton, applyButton])
        controls.orientation = .horizontal
        controls.spacing = ShellTheme.Spacing.s
        controls.alignment = .centerY
        controls.translatesAutoresizingMaskIntoConstraints = false

        let line = TableChrome.hairline()
        addSubview(rowsStack)
        addSubview(controls)
        addSubview(line)
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor), fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor), fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            rowsStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            rowsStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            rowsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 34),
            rowsStack.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -ShellTheme.Spacing.m),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            controls.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            controls.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setRows([])
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    // MARK: API

    func setColumns(names: [String], kinds: [String: ColumnKind]) {
        guard names != columnNames || kinds != self.kinds else { return }
        columnNames = names
        self.kinds = kinds
        // A row that still has no column gets the first one.
        for i in rows.indices where rows[i].column.isEmpty || !names.contains(rows[i].column) && rows[i].value.isEmpty {
            rows[i].column = names.first ?? ""
            rows[i].op = .defaultFor(kinds[rows[i].column])
        }
        rebuild()
    }

    func setRows(_ new: [FilterRow]) {
        rows = new.isEmpty ? [blankRow()] : new
        rebuild()
    }

    /// Shown when the WHERE text was typed by hand, so applying the builder would replace it.
    func setNote(_ text: String?) {
        note.stringValue = text ?? ""
        note.isHidden = text == nil
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight) }

    var preferredHeight: CGFloat {
        let n = max(1, rows.count)
        return 4 + CGFloat(n) * Self.rowHeight + CGFloat(n - 1) * 6 + 7 + 1
    }

    func focusField() {
        window?.makeFirstResponder(valueFields.last(where: { !$0.isHidden }) ?? valueFields.last)
    }

    // MARK: Building rows

    private func blankRow() -> FilterRow {
        let column = columnNames.first ?? ""
        return FilterRow(column: column, op: .defaultFor(kinds[column]), value: "")
    }

    private func rebuild() {
        for v in rowsStack.arrangedSubviews { rowsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        valueFields = []
        for (i, row) in rows.enumerated() { rowsStack.addArrangedSubview(makeRow(row, index: i)) }
        for v in rowsStack.arrangedSubviews { v.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true }
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }

    private func makeRow(_ row: FilterRow, index: Int) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true

        let column = NSPopUpButton(frame: .zero, pullsDown: false)
        column.controlSize = .small
        column.font = Theme.Fonts.chrome
        let names = columnNames.contains(row.column) || row.column.isEmpty ? columnNames : [row.column] + columnNames
        column.addItems(withTitles: names)
        column.selectItem(withTitle: row.column)
        column.target = self
        column.action = #selector(columnChanged(_:))
        column.tag = index
        column.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        column.toolTip = "Column"

        let op = NSPopUpButton(frame: .zero, pullsDown: false)
        op.controlSize = .small
        op.font = Theme.Fonts.chrome
        for o in FilterOperator.menuOrder {
            op.addItem(withTitle: o.title)
            op.lastItem?.representedObject = o.rawValue
        }
        if let i = FilterOperator.menuOrder.firstIndex(of: row.op) { op.selectItem(at: i) }
        op.target = self
        op.action = #selector(operatorChanged(_:))
        op.tag = index
        op.toolTip = "Operator"

        let field = NSTextField()
        field.controlSize = .small
        field.font = Theme.Fonts.queryField
        field.placeholderString = "Value"
        field.stringValue = row.value
        field.delegate = self
        field.tag = index
        field.isHidden = !row.op.needsValue
        field.usesSingleLineMode = true
        field.setAccessibilityLabel("Filter value")
        valueFields.append(field)

        let minus = TableChrome.iconButton("minus.circle", tip: "Remove this condition", target: self,
                                           action: #selector(removeRow(_:)), size: 12)
        minus.tag = index
        minus.isEnabled = rows.count > 1
        let plus = TableChrome.iconButton("plus.circle", tip: "Add a condition (joined with AND)", target: self,
                                          action: #selector(addRow(_:)), size: 12)
        plus.tag = index

        for v in [column, op, field, minus, plus] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            column.widthAnchor.constraint(equalToConstant: 170),
            op.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: 6),
            op.widthAnchor.constraint(equalToConstant: 118),
            field.leadingAnchor.constraint(equalTo: op.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: minus.leadingAnchor, constant: -6),
            plus.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            minus.trailingAnchor.constraint(equalTo: plus.leadingAnchor),
            field.heightAnchor.constraint(equalToConstant: 22),
            // The value keeps a usable width when the window is narrow.
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
        for v in [column, op, field, minus, plus] { v.centerYAnchor.constraint(equalTo: container.centerYAnchor).isActive = true }
        return container
    }

    // MARK: Actions

    @objc private func columnChanged(_ sender: NSPopUpButton) {
        guard rows.indices.contains(sender.tag), let title = sender.titleOfSelectedItem else { return }
        rows[sender.tag].column = title
    }

    @objc private func operatorChanged(_ sender: NSPopUpButton) {
        guard rows.indices.contains(sender.tag),
              let raw = sender.selectedItem?.representedObject as? String, let op = FilterOperator(rawValue: raw) else { return }
        rows[sender.tag].op = op
        if valueFields.indices.contains(sender.tag) {
            valueFields[sender.tag].isHidden = !op.needsValue
            if op.needsValue { window?.makeFirstResponder(valueFields[sender.tag]) }
        }
    }

    @objc private func addRow(_ sender: NSButton) {
        let at = min(sender.tag + 1, rows.count)
        rows.insert(blankRow(), at: at)
        rebuild()
        superview?.layoutSubtreeIfNeeded()
        window?.makeFirstResponder(valueFields[at])
    }

    @objc private func removeRow(_ sender: NSButton) {
        guard rows.count > 1, rows.indices.contains(sender.tag) else { return }
        rows.remove(at: sender.tag)
        rebuild()
    }

    @objc private func clearTapped() {
        let wasActive = rows.contains(where: \.isActive)
        rows = [blankRow()]
        rebuild()
        if wasActive { onApply?([]) }
    }

    @objc private func applyTapped() { onApply?(rows) }

    // MARK: Text fields

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, rows.indices.contains(field.tag) else { return }
        rows[field.tag].value = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if let field = control as? NSTextField { controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field)) }
            onApply?(rows)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onEscape?()
            return true
        case #selector(NSResponder.insertTab(_:)):
            if let field = control as? NSTextField, field === valueFields.last(where: { !$0.isHidden }) {
                onTabOut?()
                return true
            }
            return false
        default:
            return false
        }
    }
}
