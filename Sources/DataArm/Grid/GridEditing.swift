import AppKit
import DataArmCore

/// The text field placed over a cell while it is edited.
final class GridCellEditor: NSTextField, NSTextFieldDelegate {
    weak var grid: GridView?
    let row: Int
    let column: Int
    let original: CellValue

    init(grid: GridView, row: Int, column: Int, original: CellValue) {
        self.grid = grid
        self.row = row
        self.column = column
        self.original = original
        super.init(frame: .zero)
        cell = GridEditorCell(textCell: "")
        isEditable = true
        isSelectable = true
        isBordered = false
        isBezeled = false
        drawsBackground = true
        backgroundColor = Theme.Colors.gridBackground
        textColor = Theme.Colors.gridText
        font = Theme.Fonts.gridCell
        focusRingType = .exterior
        usesSingleLineMode = true
        lineBreakMode = .byClipping
        cell?.isScrollable = true
        cell?.wraps = false
        delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("GridCellEditor is built in code")
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let grid else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            grid.endEditing(commit: true)
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            grid.endEditing(commit: false)
        case #selector(NSResponder.insertTab(_:)):
            grid.endEditing(commit: true)
            grid.tabFocus(forward: true)
        case #selector(NSResponder.insertBacktab(_:)):
            grid.endEditing(commit: true)
            grid.tabFocus(forward: false)
        default:
            // ⌥↩ inserts a real line break (insertNewlineIgnoringFieldEditor), the standard Mac way.
            return false
        }
        return true
    }

    /// Focus left the field some other way (a click elsewhere): keep what was typed.
    func controlTextDidEndEditing(_ notification: Notification) {
        grid?.endEditing(commit: true)
    }
}

/// Puts the editor's text exactly where the cell drew it, so starting an edit does not make the text jump.
private final class GridEditorCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let font = self.font ?? Theme.Fonts.gridCell
        let lineHeight = (font.ascender - font.descender + font.leading).rounded(.up)
        // Same baseline as the drawn cell (capitals centred), so nothing moves when editing starts.
        let scale = controlView?.window?.backingScaleFactor ?? 2
        let y = rect.minY + Theme.Grid.baseline(for: font, in: rect.height, scale: scale) - font.ascender
        // The field editor adds 2pt of line padding on the left; together with this inset the text
        // starts at the grid's cell padding.
        let inset = Theme.Grid.cellPadding - 2
        return NSRect(x: rect.minX + inset, y: y, width: rect.width - inset * 2, height: lineHeight)
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect { drawingRect(forBounds: rect) }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: drawingRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?,
                         start selStart: Int, length selLength: Int) {
        super.select(withFrame: drawingRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate,
                     start: selStart, length: selLength)
    }
}

extension GridView {
    /// Values bigger than this open in the value viewer instead of an in-cell editor.
    private static let maxInlineEditBytes = 256 * 1024

    /// Start editing the focused cell. `initialText` replaces the value (the user started typing).
    /// Returns false if the cell cannot be edited in place.
    @discardableResult
    func beginEditing(initialText: String?) -> Bool {
        guard editor == nil, let dataSource, !selection.isEmpty,
              selection.focusColumn < displayColumns.count, selection.focusRow < rowCount else { return false }
        let row = selection.focusRow
        let display = selection.focusColumn
        let column = displayColumns[display].dataIndex
        guard dataSource.gridCanEdit(row: row, column: column) else { return false }

        var value = dataSource.gridCell(row: row, column: column)
        // A placeholder ("DEFAULT", "auto") is a hint, not a value: the edit starts empty.
        if case .placeholder = dataSource.gridCellState(row: row, column: column) { value = .text("") }
        let text: String
        switch value {
        case .null: text = ""
        case .text(let string): text = string
        case .bytes: return false // binary is never edited as text
        }
        if initialText == nil, text.utf8.count > Self.maxInlineEditBytes { return false }

        setSelection(.cell(row, display), scrollToFocus: true)
        let field = GridCellEditor(grid: self, row: row, column: column, original: value)
        field.alignment = displayColumns[display].alignsRight ? .right : .left
        if displayColumns[display].alignsRight { field.font = Theme.Fonts.gridCellNumeric }
        field.stringValue = initialText ?? text
        field.frame = cellRect(row: row, displayColumn: display)
        table.addSubview(field)
        editor = field
        window?.makeFirstResponder(field)
        if let fieldEditor = field.currentEditor() {
            fieldEditor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
        redrawRow(row)
        return true
    }

    /// Finish the current edit, if any. Commit tells the delegate about a changed value.
    func endEditing(commit: Bool) {
        guard let field = editor else { return }
        editor = nil // first, so the end-editing notification from removing the field does nothing
        let newText = field.stringValue
        let fieldHadFocus = (window?.firstResponder as? NSText).map { $0.delegate === field } ?? false
        field.delegate = nil
        field.abortEditing()
        field.removeFromSuperview()
        if fieldHadFocus { window?.makeFirstResponder(table) }
        redrawRow(field.row)

        guard commit else { return }
        let changed: Bool
        switch field.original {
        case .null: changed = !newText.isEmpty
        case .text(let old): changed = old != newText
        case .bytes: changed = false
        }
        if changed {
            delegate?.grid(self, commitEdit: .text(newText), row: field.row, column: field.column)
        }
    }

    func positionEditor() {
        guard let field = editor,
              let display = displayColumns.firstIndex(where: { $0.dataIndex == field.column }) else { return }
        field.frame = cellRect(row: field.row, displayColumn: display)
    }

    func redrawRow(_ row: Int) {
        redrawRows()
    }

    // MARK: Value viewer

    func showValueViewer() {
        guard let dataSource, !selection.isEmpty, selection.focusColumn < displayColumns.count,
              selection.focusRow < rowCount else { return NSSound.beep() }
        endEditing(commit: true)
        let row = selection.focusRow
        let display = selection.focusColumn
        let tableColumn = displayColumns[display]
        scrollToCell(row: row, displayColumn: display)
        let value = dataSource.gridCell(row: row, column: tableColumn.dataIndex)
        valueViewer?.close()
        let viewer = ValueViewerPopover(column: tableColumn.resultColumn, value: value)
        valueViewer = viewer
        viewer.show(relativeTo: cellRect(row: row, displayColumn: display), of: table)
    }

    // MARK: Context menu

    func contextMenu(row: Int?, displayColumn: Int?) -> NSMenu? {
        guard let row, let displayColumn else { return nil }
        endEditing(commit: true)
        if !selection.contains(row: row, column: displayColumn), !(selection.isWholeRows && selection.contains(row: row)) {
            setSelection(.cell(row, displayColumn), scrollToFocus: false)
        }
        guard let range = selectedRange, let dataSource else { return nil }
        let column = displayColumns[displayColumn].dataIndex

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("Copy", #selector(menuCopy)))
        let formats = delegate?.gridCopyFormats(self) ?? []
        if !formats.isEmpty {
            let copyAs = NSMenuItem(title: "Copy As", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for format in formats {
                let formatItem = item(format, #selector(menuCopyAs(_:)))
                formatItem.representedObject = format
                submenu.addItem(formatItem)
            }
            copyAs.submenu = submenu
            menu.addItem(copyAs)
        }
        let names = range.columns.count == 1 ? "Copy Column Name" : "Copy Column Names"
        menu.addItem(item(names, #selector(menuCopyColumnNames)))
        menu.addItem(.separator())
        if delegate?.gridAcceptsPaste(self) == true {
            menu.addItem(item("Paste", #selector(menuPaste)))
            menu.addItem(item("Paste as New Rows", #selector(menuPasteNewRows)))
            menu.addItem(item("Clone Row", #selector(menuClone)))
            menu.addItem(item("Revert Selected", #selector(menuRevert)))
            menu.addItem(.separator())
        }
        menu.addItem(item("View Value", #selector(menuViewValue)))
        let setNull = item("Set NULL", #selector(menuSetNull))
        setNull.isEnabled = dataSource.gridCanEdit(row: row, column: column) && columns[column].isNullable
        menu.addItem(setNull)
        menu.addItem(item("Filter by This Value", #selector(menuFilter)))
        menu.addItem(.separator())
        let rowCount = range.rows.count
        menu.addItem(item(rowCount == 1 ? "Delete Row" : "Delete \(rowCount.formatted()) Rows", #selector(menuDeleteRows)))

        delegate?.grid(self, willShowMenu: menu, forRow: row, column: column)
        return menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func menuCopy() { copySelection() }

    @objc private func menuCopyAs(_ sender: NSMenuItem) {
        guard let format = sender.representedObject as? String, let range = selectedRange else { return }
        delegate?.grid(self, copy: range, as: format)
    }

    /// ⌥⌘C: the selected columns' names, comma separated.
    func copyColumnNames() { menuCopyColumnNames() }

    @objc private func menuCopyColumnNames() {
        guard let range = selectedRange else { return }
        let names = range.columns.map { columns[$0].name }.joined(separator: ", ")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names, forType: .string)
    }

    @objc private func menuViewValue() { showValueViewer() }
    @objc private func menuPaste() { delegate?.gridPaste(self, asNewRows: false) }
    @objc private func menuPasteNewRows() { delegate?.gridPaste(self, asNewRows: true) }
    @objc private func menuClone() { delegate?.gridDuplicateRows(self) }
    @objc private func menuRevert() { delegate?.gridRevertCells(self) }
    @objc private func menuSetNull() { requestSetNull() }
    @objc private func menuDeleteRows() { requestDeleteRows() }

    @objc private func menuFilter() {
        guard let focused = focusedCell else { return }
        delegate?.grid(self, filterByValueAt: focused.row, column: focused.column)
    }
}

/// Default copy: tab-separated values, one line per row. Values with tabs, line breaks or quotes are
/// wrapped in double quotes the way spreadsheets expect.
enum GridCopy {
    @MainActor
    static func tsv(_ range: GridRange, from source: GridDataSource) -> String {
        var out = String()
        for row in range.rows {
            for (index, column) in range.columns.enumerated() {
                if index > 0 { out += "\t" }
                out += field(source.gridCell(row: row, column: column))
            }
            out += "\n"
        }
        return out
    }

    static func field(_ value: CellValue) -> String {
        switch value {
        case .null:
            return "NULL"
        case .bytes(let data):
            return "0x" + data.map { String(format: "%02X", $0) }.joined()
        case .text(let text):
            if text.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\"" }) {
                return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return text
        }
    }
}
