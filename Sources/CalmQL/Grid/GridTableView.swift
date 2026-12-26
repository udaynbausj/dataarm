import AppKit

/// The table under the grid. NSTableView's own row selection is switched off; this subclass turns mouse and
/// keyboard input into the grid's cell selection. Keys go through `interpretKeyEvents`, so the user's key
/// bindings apply and each key maps to a standard action like `moveUp(_:)`.
final class GridTableView: NSTableView {
    weak var grid: GridView?

    override var acceptsFirstResponder: Bool { true }

    /// Columns swap while a header is being dragged; the cells must swap in the same frame.
    override func moveColumn(_ oldIndex: Int, toColumn newIndex: Int) {
        super.moveColumn(oldIndex, toColumn: newIndex)
        grid?.updateColumnGeometry()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        grid?.selectionEmphasisChanged()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        grid?.selectionEmphasisChanged()
        return resigned
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let grid else { return }
        grid.endEditing(commit: true)
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard let row = grid.row(atY: point.y, clamp: true),
              let column = grid.displayColumn(atX: point.x, clamp: true) else { return }

        if event.clickCount == 2 {
            grid.handleDoubleClick(row: row, displayColumn: column)
            return
        }
        grid.clickCell(row: row, displayColumn: column, extend: event.modifierFlags.contains(.shift))

        // Track the drag here rather than in mouseDragged so periodic events can keep autoscrolling
        // while the pointer rests outside the grid.
        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        var last = event
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if next.type == .leftMouseUp { break }
            if next.type == .leftMouseDragged { last = next }
            autoscroll(with: last)
            let point = convert(last.locationInWindow, from: nil)
            if let row = grid.row(atY: point.y, clamp: true),
               let column = grid.displayColumn(atX: point.x, clamp: true) {
                grid.dragCell(row: row, displayColumn: column)
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let row = grid.row(atY: point.y, clamp: false)
        let column = grid.displayColumn(atX: point.x, clamp: false)
        window?.makeFirstResponder(self)
        return grid.contextMenu(row: row, displayColumn: column)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func doCommand(by selector: Selector) {
        if responds(to: selector) {
            perform(selector, with: nil)
        } else {
            super.doCommand(by: selector)
        }
    }

    override func insertText(_ insertString: Any) {
        guard let grid else { return }
        let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        if text == " " {
            grid.showValueViewer()
        } else if !text.isEmpty, !grid.beginEditing(initialText: text) {
            NSSound.beep()
        }
    }

    override func moveUp(_ sender: Any?) { grid?.moveFocus(rowBy: -1, columnBy: 0, extend: false) }
    override func moveDown(_ sender: Any?) { grid?.moveFocus(rowBy: 1, columnBy: 0, extend: false) }
    override func moveLeft(_ sender: Any?) { grid?.moveFocus(rowBy: 0, columnBy: -1, extend: false) }
    override func moveRight(_ sender: Any?) { grid?.moveFocus(rowBy: 0, columnBy: 1, extend: false) }
    override func moveUpAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: -1, columnBy: 0, extend: true) }
    override func moveDownAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: 1, columnBy: 0, extend: true) }
    override func moveLeftAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: 0, columnBy: -1, extend: true) }
    override func moveRightAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: 0, columnBy: 1, extend: true) }

    override func insertTab(_ sender: Any?) { grid?.tabFocus(forward: true) }
    override func insertBacktab(_ sender: Any?) { grid?.tabFocus(forward: false) }

    // ⌘↑ / ⌘↓: first and last row.
    override func moveToBeginningOfDocument(_ sender: Any?) { grid?.moveFocus(toRow: 0, column: nil, extend: false) }
    override func moveToEndOfDocument(_ sender: Any?) { grid?.moveFocus(toRow: Int.max / 2, column: nil, extend: false) }
    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        grid?.moveFocus(toRow: 0, column: nil, extend: true)
    }
    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        grid?.moveFocus(toRow: Int.max / 2, column: nil, extend: true)
    }

    // Home / End and ⌘← / ⌘→: first and last column of the row. ⌘↑ / ⌘↓ already cover rows.
    override func scrollToBeginningOfDocument(_ sender: Any?) { grid?.moveFocus(toRow: nil, column: 0, extend: false) }
    override func scrollToEndOfDocument(_ sender: Any?) { grid?.moveFocus(toRow: nil, column: Int.max / 2, extend: false) }
    override func moveToLeftEndOfLine(_ sender: Any?) { grid?.moveFocus(toRow: nil, column: 0, extend: false) }
    override func moveToRightEndOfLine(_ sender: Any?) { grid?.moveFocus(toRow: nil, column: Int.max / 2, extend: false) }
    override func moveToBeginningOfLine(_ sender: Any?) { moveToLeftEndOfLine(sender) }
    override func moveToEndOfLine(_ sender: Any?) { moveToRightEndOfLine(sender) }
    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        grid?.moveFocus(toRow: nil, column: 0, extend: true)
    }
    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) {
        grid?.moveFocus(toRow: nil, column: Int.max / 2, extend: true)
    }

    override func scrollPageUp(_ sender: Any?) { pageUp(sender) }
    override func scrollPageDown(_ sender: Any?) { pageDown(sender) }
    override func pageUp(_ sender: Any?) { grid?.moveFocus(rowBy: -pageRows, columnBy: 0, extend: false) }
    override func pageDown(_ sender: Any?) { grid?.moveFocus(rowBy: pageRows, columnBy: 0, extend: false) }
    override func pageUpAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: -pageRows, columnBy: 0, extend: true) }
    override func pageDownAndModifySelection(_ sender: Any?) { grid?.moveFocus(rowBy: pageRows, columnBy: 0, extend: true) }

    private var pageRows: Int {
        max(1, Int(enclosingScrollView?.contentView.bounds.height ?? 220) / Int(Theme.Grid.rowHeight) - 2)
    }

    override func insertNewline(_ sender: Any?) {
        guard let grid else { return }
        if !grid.beginEditing(initialText: nil) { grid.showValueViewer() }
    }

    override func cancelOperation(_ sender: Any?) { grid?.collapseSelection() }

    // ⌫ on whole rows asks to delete them; ⌘⌫ always does.
    override func deleteBackward(_ sender: Any?) {
        guard let grid else { return }
        if grid.selection.isWholeRows { grid.requestDeleteRows() } else { NSSound.beep() }
    }
    override func deleteForward(_ sender: Any?) { deleteBackward(sender) }
    override func deleteToBeginningOfLine(_ sender: Any?) { grid?.requestDeleteRows() }

    @objc func copy(_ sender: Any?) { grid?.copySelection() }

    @objc func paste(_ sender: Any?) {
        guard let grid else { return }
        grid.delegate?.gridPaste(grid, asNewRows: false)
    }

    // ⌘D clones rows, ⌥⌘Z reverts cells, as in DataGrip. Caught before the menus, while the grid has focus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let grid, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "d" {
            grid.delegate?.gridDuplicateRows(grid)
            return true
        }
        if flags == [.command, .option], key == "z" {
            grid.delegate?.gridRevertCells(grid)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func selectAll(_ sender: Any?) { grid?.selectAllCells() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return grid?.selectedRange != nil
        case #selector(selectAll(_:)): return (grid?.rowCount ?? 0) > 0
        default: return super.validateUserInterfaceItem(item)
        }
    }
}
