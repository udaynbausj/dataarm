import AppKit
import DataArmCore

/// The column popover, opened from the header button or a right-click on a header: sort, a filter for this
/// column, its most frequent values, and column chores (copy name, hide, show hidden, size to fit).
///
/// The popover edits a draft. Nothing changes until Apply (or Return in the value field), so typing a value
/// never runs a query per keystroke.
@MainActor
final class GridColumnPopover: NSObject, NSPopoverDelegate, NSTextFieldDelegate {
    private weak var grid: GridView?
    let column: Int
    private let resultColumn: ResultColumn
    private let popover = NSPopover()
    private let stack = NSStackView()
    private var draft: GridColumnFilter
    private let operators: [GridFilterOperator]

    private let operatorPopup = NSPopUpButton()
    let valueField = NSTextField()
    private let secondField = NSTextField()
    private let andLabel = NSTextField(labelWithString: "and")
    private let secondRow = NSStackView()
    private let topValuesBox = NSStackView()
    private var topChecks: [(button: NSButton, value: CellValue)] = []
    private var topTask: Task<Void, Never>?
    private var topTimeout: DispatchWorkItem?
    /// The list text we put in the value field for ticked values, to tell if the user typed over it.
    private var listShown: String?

    var onClose: (() -> Void)?
    var isShown: Bool { popover.isShown }
    var contentView: NSView? { popover.contentViewController?.view }

    /// Top values arrive late or never. Tests and screenshots wait on this.
    private(set) var topValuesState: TopValuesState = .waiting
    enum TopValuesState: Equatable { case waiting, shown(Int), none }

    static let topValuesTimeout: TimeInterval = 1.5
    private static let isScreenshotRun = CommandLine.arguments.contains { $0 == "--screenshot-dir" || $0 == "--snapshot" }

    init(grid: GridView, column: Int) {
        self.grid = grid
        self.column = column
        self.resultColumn = grid.columns[column]
        operators = GridFilterOperator.choices(for: resultColumn.kind)
        let current = grid.delegate?.grid(grid, filterFor: column)
        draft = current ?? GridColumnFilter(op: GridFilterOperator.defaultChoice(for: resultColumn.kind))
        super.init()
        // Screenshot runs never become the active app, and a transient popover closes in an inactive app.
        popover.behavior = Self.isScreenshotRun ? .applicationDefined : .transient
        popover.animates = false
        popover.delegate = self
        // Same light or dark as the grid it belongs to.
        popover.appearance = grid.effectiveAppearance
        popover.contentViewController = makeContent(hasFilter: current != nil)
    }

    func show(relativeTo rect: NSRect, of view: NSView) {
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
        if !valueField.isHidden, valueField.window != nil {
            valueField.window?.makeFirstResponder(valueField)
            valueField.currentEditor()?.selectAll(nil)
        }
        loadTopValues()
    }

    func close() {
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        topTask?.cancel()
        topTimeout?.cancel()
        onClose?()
    }

    // MARK: Building

    private var features: GridColumnFeatures { grid.map { $0.delegate?.gridColumnFeatures($0) ?? [] } ?? [] }
    private var supportsFilters: Bool { features.contains(.filter) }

    private func makeContent(hasFilter: Bool) -> NSViewController {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 8, bottom: 8, right: 8)

        let name = NSTextField(labelWithString: resultColumn.name)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        let type = NSTextField(labelWithString: resultColumn.typeName.lowercased())
        type.font = .systemFont(ofSize: 11)
        type.textColor = Theme.Colors.headerType
        let title = NSStackView(views: [name, type])
        title.spacing = 6
        title.alignment = .firstBaseline
        title.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 4, right: 6)
        add(title)

        if features.contains(.sort) {
            let sort = grid?.sortState(ofColumn: column)
            add(PopoverRow(title: "Sort Ascending", symbol: "arrow.up", checked: sort == true, target: self, action: #selector(sortAscending)))
            add(PopoverRow(title: "Sort Descending", symbol: "arrow.down", checked: sort == false, target: self, action: #selector(sortDescending)))
            let clearSort = PopoverRow(title: "Clear Sort", symbol: nil, checked: false, target: self, action: #selector(clearSort))
            clearSort.isEnabled = sort != nil
            add(clearSort)
        }

        if supportsFilters {
            if features.contains(.sort) { add(Separator()) }
            add(sectionLabel("Filter"))
            add(makeFilterEditor())
            topValuesBox.orientation = .vertical
            topValuesBox.alignment = .leading
            topValuesBox.spacing = 0
            topValuesBox.isHidden = true
            add(topValuesBox)
            add(makeFilterButtons(hasFilter: hasFilter))
        }

        if features.contains(.sort) || supportsFilters { add(Separator()) }
        add(PopoverRow(title: "Copy Column Name", symbol: "doc.on.doc", checked: false, target: self, action: #selector(copyName)))
        let hide = PopoverRow(title: "Hide Column", symbol: "eye.slash", checked: false, target: self, action: #selector(hideColumn))
        hide.isEnabled = (grid?.displayColumns.count ?? 0) > 1
        add(hide)
        let columnsRow = PopoverRow(title: "Columns…", symbol: "list.bullet", checked: false, target: self, action: #selector(showColumnsMenu(_:)))
        add(columnsRow)
        add(PopoverRow(title: "Size to Fit", symbol: "arrow.left.and.right", checked: false, target: self, action: #selector(sizeToFit)))

        let controller = NSViewController()
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = PopoverBackground()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        controller.view = root
        root.frame.size = root.fittingSize
        return controller
    }

    private static let width: CGFloat = 300
    private var innerWidth: CGFloat { Self.width - 16 }

    private func add(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
    }

    private func sectionLabel(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = Theme.Colors.secondaryText
        let box = NSStackView(views: [label])
        box.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 2, right: 6)
        return box
    }

    private func makeFilterEditor() -> NSView {
        for op in operators { operatorPopup.addItem(withTitle: op.title) }
        if !operators.contains(draft.op) { draft.op = operators[0] }
        operatorPopup.selectItem(at: operators.firstIndex(of: draft.op) ?? 0)
        operatorPopup.target = self
        operatorPopup.action = #selector(operatorChanged)
        operatorPopup.controlSize = .regular
        operatorPopup.setContentHuggingPriority(.required, for: .horizontal)

        for field in [valueField, secondField] {
            field.font = Theme.Fonts.gridCell
            field.delegate = self
            field.lineBreakMode = .byTruncatingTail
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        valueField.placeholderString = GridFilterOperator.isOrdered(resultColumn.kind) ? "value" : "text"
        secondField.placeholderString = "value"
        valueField.stringValue = draft.op == .oneOf ? Self.listText(draft.values) : draft.value
        secondField.stringValue = draft.secondValue
        if draft.op == .oneOf { listShown = valueField.stringValue }

        let first = NSStackView(views: [operatorPopup, valueField])
        first.spacing = 6
        andLabel.textColor = Theme.Colors.secondaryText
        andLabel.alignment = .right
        secondRow.setViews([andLabel, secondField], in: .leading)
        secondRow.spacing = 6

        let editor = NSStackView(views: [first, secondRow])
        editor.orientation = .vertical
        editor.alignment = .leading
        editor.spacing = 6
        editor.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 4, right: 6)
        first.widthAnchor.constraint(equalTo: editor.widthAnchor, constant: -12).isActive = true
        // Both now share an ancestor, so they may be tied: "and" sits under the operator.
        andLabel.widthAnchor.constraint(equalTo: operatorPopup.widthAnchor).isActive = true
        secondRow.widthAnchor.constraint(equalTo: editor.widthAnchor, constant: -12).isActive = true
        syncFieldsToOperator()
        return editor
    }

    private func makeFilterButtons(hasFilter: Bool) -> NSView {
        let clear = NSButton(title: "Clear Filter", target: self, action: #selector(clearFilter))
        clear.bezelStyle = .push
        clear.controlSize = .small
        clear.isEnabled = hasFilter
        let apply = NSButton(title: "Apply", target: self, action: #selector(applyFilter))
        apply.bezelStyle = .push
        apply.controlSize = .small
        apply.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [clear, spacer, apply])
        row.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 2, right: 6)
        return row
    }

    private func syncFieldsToOperator() {
        let op = draft.op
        valueField.isHidden = !op.needsValue
        secondRow.isHidden = !op.needsSecondValue
        if op == .oneOf { valueField.placeholderString = "a, b, c" }
        resize()
    }

    private func resize() {
        guard let view = popover.contentViewController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        if popover.isShown { popover.contentSize = size } else { view.frame.size = size }
    }

    // MARK: Top values

    private func loadTopValues() {
        guard supportsFilters, features.contains(.topValues), let grid, let delegate = grid.delegate else {
            topValuesState = .none
            return
        }
        let column = column
        topTask = Task { [weak self, weak grid] in
            guard let grid else { return }
            let values = await delegate.grid(grid, topValuesFor: column)
            guard let self, !Task.isCancelled else { return }
            self.topTimeout?.cancel()
            self.showTopValues(values ?? [])
        }
        // Slow is the same as nothing: no spinner, and stop the owner's work.
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.topValuesState == .waiting else { return }
            self.topTask?.cancel()
            self.topValuesState = .none
        }
        topTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.topValuesTimeout, execute: timeout)
    }

    private func showTopValues(_ values: [GridTopValue]) {
        guard topValuesState == .waiting else { return }
        // When every value occurs once (an id, a timestamp) the list says nothing useful.
        let repeated = values.contains { $0.count > 1 && $0.value != .null }
        guard !values.isEmpty, repeated || values.count <= 3 else { topValuesState = .none; return }
        topValuesState = .shown(values.count)
        let checked = Set(draft.op == .oneOf ? draft.values : [])
        topValuesBox.addArrangedSubview(sectionLabel("Top values"))
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        for top in values.prefix(12) {
            let isNull: Bool
            let text: String
            switch top.value {
            case .null: isNull = true; text = Theme.Grid.nullStyle == .angleBrackets ? "<null>" : "NULL"
            case .text(let t): isNull = false; text = t.isEmpty ? "(empty)" : String(t.prefix(80))
            case .bytes(let d): isNull = false; text = CellRenderer.binaryPreview(d)
            }
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(topValueToggled(_:)))
            box.attributedTitle = NSAttributedString(string: text, attributes: [
                .font: text == "(empty)" ? Theme.Fonts.gridCellItalic : Theme.Fonts.gridCell,
                .foregroundColor: isNull || text == "(empty)" ? Theme.Colors.nullText : Theme.Colors.gridText,
            ])
            box.lineBreakMode = .byTruncatingTail
            box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if case .text(let t) = top.value, checked.contains(t) { box.state = .on }
            if isNull, draft.op == .isNull { box.state = .on }
            let count = NSTextField(labelWithString: formatter.string(from: NSNumber(value: top.count)) ?? "\(top.count)")
            count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            count.textColor = Theme.Colors.secondaryText
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let row = NSStackView(views: [box, spacer, count])
            row.spacing = 8
            row.edgeInsets = NSEdgeInsets(top: 1, left: 8, bottom: 1, right: 8)
            topValuesBox.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            topChecks.append((box, top.value))
        }
        topValuesBox.isHidden = false
        resize()
    }

    @objc private func topValueToggled(_ sender: NSButton) {
        guard let index = topChecks.firstIndex(where: { $0.button === sender }) else { return }
        let toggledNull = topChecks[index].value == .null
        if sender.state == .on {
            // NULL cannot share an IN list, so it is a choice of its own.
            for (button, value) in topChecks where button !== sender && (toggledNull || value == .null) {
                button.state = .off
            }
        }
        let ticked = topChecks.filter { $0.button.state == .on }.map(\.value)
        if ticked == [.null] {
            draft.op = .isNull
        } else {
            let texts = ticked.compactMap { value -> String? in
                if case .text(let t) = value { return t }
                if case .bytes(let d) = value { return GridCopy.field(.bytes(d)) }
                return nil
            }
            if texts.isEmpty {
                draft.op = GridFilterOperator.defaultChoice(for: resultColumn.kind)
                draft.values = []
                valueField.stringValue = ""
                listShown = nil
            } else {
                draft.op = .oneOf
                draft.values = texts
                valueField.stringValue = Self.listText(texts)
                listShown = valueField.stringValue
            }
        }
        if let i = operators.firstIndex(of: draft.op) { operatorPopup.selectItem(at: i) }
        syncFieldsToOperator()
    }

    /// `a, b, 'c, d'` — items with commas or quotes are quoted the SQL way.
    nonisolated static func listText(_ values: [String]) -> String {
        values.map { v in
            v.contains(",") || v.contains("'") || v != v.trimmingCharacters(in: .whitespaces)
                ? "'" + v.replacingOccurrences(of: "'", with: "''") + "'" : v
        }.joined(separator: ", ")
    }

    /// Reverse of `listText`.
    nonisolated static func parseList(_ text: String) -> [String] {
        var items: [String] = []
        var current = ""
        var quoted = false
        var wasQuoted = false
        let chars = Array(text)
        var i = 0
        func flush() {
            let item = wasQuoted ? current : current.trimmingCharacters(in: .whitespaces)
            if wasQuoted || !item.isEmpty { items.append(item) }
            current = ""
            wasQuoted = false
        }
        while i < chars.count {
            let c = chars[i]
            if quoted {
                if c == "'" {
                    if i + 1 < chars.count, chars[i + 1] == "'" { current.append("'"); i += 2; continue }
                    quoted = false
                } else {
                    current.append(c)
                }
            } else if c == "'", current.trimmingCharacters(in: .whitespaces).isEmpty {
                quoted = true
                wasQuoted = true
                current = ""
            } else if c == "," {
                flush()
            } else if !wasQuoted {
                current.append(c)
            }
            i += 1
        }
        flush()
        return items
    }

    // MARK: Actions

    @objc private func operatorChanged() {
        let index = operatorPopup.indexOfSelectedItem
        guard operators.indices.contains(index) else { return }
        draft.op = operators[index]
        syncFieldsToOperator()
        if !valueField.isHidden { valueField.window?.makeFirstResponder(valueField) }
    }

    /// The draft with the fields' text read in.
    func currentDraft() -> GridColumnFilter {
        var filter = draft
        filter.value = valueField.stringValue
        filter.secondValue = secondField.stringValue
        if filter.op == .oneOf {
            if valueField.stringValue != listShown { filter.values = Self.parseList(valueField.stringValue) }
            filter.value = ""
        } else {
            filter.values = []
        }
        if !filter.op.needsValue { filter.value = "" }
        if !filter.op.needsSecondValue { filter.secondValue = "" }
        return filter
    }

    @objc func applyFilter() {
        guard let grid else { return }
        let filter = currentDraft()
        guard filter.isComplete else {
            NSSound.beep()
            return
        }
        close()
        grid.delegate?.grid(grid, applyFilter: filter, forColumn: column)
        grid.columnFiltersDidChange()
    }

    @objc private func clearFilter() {
        guard let grid else { return }
        close()
        grid.delegate?.grid(grid, clearFilterForColumn: column)
        grid.columnFiltersDidChange()
    }

    @objc private func sortAscending() { requestSort(true) }
    @objc private func sortDescending() { requestSort(false) }
    @objc private func clearSort() { requestSort(nil) }

    private func requestSort(_ ascending: Bool?) {
        guard let grid else { return }
        let additive = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        close()
        grid.delegate?.grid(grid, requestSort: ascending, column: column, additive: additive)
    }

    @objc private func copyName() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(resultColumn.name, forType: .string)
        close()
    }

    @objc private func hideColumn() {
        guard let grid else { return }
        close()
        grid.setColumn(column, hidden: true)
    }

    @objc private func sizeToFit() {
        guard let grid else { return }
        close()
        grid.sizeColumnToFit(column)
    }

    @objc private func showColumnsMenu(_ sender: NSView) {
        guard let grid else { return }
        let menu = grid.columnsMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX - 8, y: sender.bounds.minY), in: sender)
    }

    // MARK: Text fields

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            applyFilter()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        return false
    }
}

/// A full-width row that acts like a menu item: optional symbol, title, a tick when chosen, hover highlight.
@MainActor
final class PopoverRow: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private let checked: Bool
    private let symbolName: String?
    private let rowTitle: String

    init(title: String, symbol: String?, checked: Bool, target: AnyObject?, action: Selector) {
        self.checked = checked
        self.symbolName = symbol
        self.rowTitle = title
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = ""
        setButtonType(.momentaryChange)
        setAccessibilityLabel(title)
        setAccessibilityValue(checked ? "selected" : nil)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        if hovering, isEnabled {
            Theme.Colors.headerPressed.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let color: NSColor = isEnabled ? Theme.Colors.headerText : Theme.Colors.headerType
        var x: CGFloat = 8
        if let symbolName, let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular)) {
            let tinted = image.gridTinted(isEnabled ? Theme.Colors.secondaryText : Theme.Colors.headerType)
            let size = tinted.size
            tinted.draw(in: NSRect(x: x + (16 - size.width) / 2, y: (rect.midY - size.height / 2).rounded(),
                                   width: size.width, height: size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        x += 22
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: color]
        let text = rowTitle as NSString
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: x, y: (rect.midY - size.height / 2).rounded()), withAttributes: attributes)
        if checked, let tick = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Selected")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))?.gridTinted(Theme.Colors.accent) {
            let s = tick.size
            tick.draw(in: NSRect(x: rect.maxX - 10 - s.width, y: (rect.midY - s.height / 2).rounded(), width: s.width, height: s.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

/// Solid ground for the popover's content, so text and controls read the same on any desktop.
private final class PopoverBackground: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.gutterBackground.cgColor
        }
    }
}

/// A thin line between popover sections.
private final class Separator: NSBox {
    init() {
        super.init(frame: .zero)
        boxType = .separator
    }

    required init?(coder: NSCoder) { fatalError("built in code") }
}

extension NSImage {
    /// A copy of a template symbol filled with `color`, resolved when drawn.
    func gridTinted(_ color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { bounds in
            self.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
    }
}
