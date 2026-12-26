import AppKit
import DataArmCore

/// A borderless one-line field that can draw a red outline when its text was refused.
@MainActor
final class QueryTextField: NSTextField {
    var showsError = false {
        didSet {
            guard showsError != oldValue else { return }
            needsDisplay = true
            updateLayer()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        cell?.isScrollable = true
        cell?.wraps = false
        font = Theme.Fonts.queryField
        textColor = Theme.Colors.gridText
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    /// ⌃Space while typing here: open the suggestions.
    var onControlSpace: (() -> Void)?
    /// The text changed (typing or code that also wants the clear button updated).
    var onTextChange: (() -> Void)?

    func textChanged() { onTextChange?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 49, flags.contains(.control), !flags.contains(.command), currentEditor() != nil {
            onControlSpace?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 3
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = showsError ? 1 : 0
            layer?.borderColor = NSColor.systemRed.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayer()
    }
}

/// A grey keyword in front of a field ("WHERE", "ORDER BY"). A click on it puts the caret in the field.
@MainActor
final class KeywordLabel: NSTextField {
    private weak var field: NSTextField?

    init(_ word: String, for field: NSTextField) {
        self.field = field
        super.init(frame: .zero)
        stringValue = word
        isEditable = false
        isSelectable = false
        isBordered = false
        isBezeled = false
        drawsBackground = false
        font = Theme.Fonts.queryField
        textColor = Theme.Colors.placeholderText
        toolTip = field.toolTip
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override func mouseDown(with event: NSEvent) {
        guard let field else { return }
        window?.makeFirstResponder(field)
        field.currentEditor()?.moveToEndOfDocument(nil)
    }
}

/// The slim row right above the grid, as in DataGrip: [builder] WHERE field | ORDER BY field [search].
/// Return applies a field, Esc goes back to the grid. A refused WHERE gets a red outline and the server's
/// message on a small line under the row.
@MainActor
final class QueryFieldsView: NSView, NSTextFieldDelegate, NSSearchFieldDelegate {
    var onApplyWhere: ((String) -> Void)?
    var onApplyOrderBy: ((String) -> Void)?
    var onSearch: ((String) -> Void)?
    var onToggleBuilder: (() -> Void)?
    var onEscape: (() -> Void)?

    let whereField = QueryTextField()
    let orderField = QueryTextField()
    /// Suggestions under the caret in both fields, with the console's popup.
    let completion = QueryFieldCompletion()
    private let whereClear = QueryFieldsView.clearButton()
    private let orderClear = QueryFieldsView.clearButton()
    let searchField = NSSearchField()
    private let builderButton: NSButton
    private let errorLabel = TableChrome.label("", size: 11, color: .systemRed)
    private let errorRow = NSView()
    private var searchTimer: Timer?

    static let rowHeight: CGFloat = 28

    override init(frame: NSRect) {
        builderButton = TableChrome.iconButton("slider.horizontal.3", tip: "Condition builder", toggle: true, size: 12)
        super.init(frame: frame)
        let fill = ColorView(Theme.Colors.queryFieldBackground)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)

        builderButton.target = self
        builderButton.action = #selector(builderTapped)

        whereField.delegate = self
        whereField.setAccessibilityLabel("WHERE clause")
        whereField.toolTip = "WHERE clause, sent as typed. Return applies, Esc goes back to the rows (⌘F)"
        orderField.delegate = self
        orderField.setAccessibilityLabel("ORDER BY")
        orderField.toolTip = "ORDER BY, e.g. created_at DESC, id. Return applies"

        completion.clauseFor = { [weak orderField] field in field === orderField ? .orderBy : .whereCondition }
        for (field, clear) in [(whereField, whereClear), (orderField, orderClear)] {
            field.onControlSpace = { [weak self, weak field] in
                guard let self, let field else { return }
                self.completion.refresh(field, forced: true)
            }
            field.onTextChange = { [weak self] in self?.updateClearButtons() }
            clear.target = self
            clear.action = #selector(clearTapped(_:))
        }
        whereClear.toolTip = "Clear WHERE"
        orderClear.toolTip = "Clear ORDER BY"

        searchField.placeholderString = "Search text"
        searchField.toolTip = "Finds rows where any text column contains this: LIKE '%…%' over text, ENUM, SET and JSON columns, ANDed with WHERE"
        searchField.controlSize = .small
        searchField.font = Theme.Fonts.chrome.withSize(12)
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let whereIcon = Self.icon("line.3.horizontal.decrease", "WHERE")
        let orderIcon = Self.icon("arrow.up.arrow.down", "ORDER BY")
        // The keywords stay in place and typing starts after them, as in DataGrip. Hint text would vanish on the first key.
        let whereWord = KeywordLabel("WHERE", for: whereField)
        let orderWord = KeywordLabel("ORDER BY", for: orderField)
        let divider = ColorView(Theme.Colors.headerLine)
        let line = ColorView(Theme.Colors.headerLine)

        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isSelectable = true
        errorLabel.font = Theme.Fonts.chrome.withSize(11)
        errorRow.isHidden = true

        for v in [builderButton, whereIcon, whereWord, whereField, whereClear, divider, orderIcon, orderWord, orderField, orderClear,
                  searchField, line, errorRow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorRow.addSubview(errorLabel)

        let top = topAnchor
        let mid = { (v: NSView) in v.centerYAnchor.constraint(equalTo: top, constant: Self.rowHeight / 2) }
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor), fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor), fill.bottomAnchor.constraint(equalTo: bottomAnchor),

            builderButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), mid(builderButton),
            whereIcon.leadingAnchor.constraint(equalTo: builderButton.trailingAnchor, constant: 4), mid(whereIcon),
            whereWord.leadingAnchor.constraint(equalTo: whereIcon.trailingAnchor, constant: 6),
            whereWord.firstBaselineAnchor.constraint(equalTo: whereField.firstBaselineAnchor),
            whereField.leadingAnchor.constraint(equalTo: whereWord.trailingAnchor, constant: 6), mid(whereField),
            whereField.heightAnchor.constraint(equalToConstant: 20),

            whereClear.leadingAnchor.constraint(equalTo: whereField.trailingAnchor, constant: 2), mid(whereClear),
            orderClear.leadingAnchor.constraint(equalTo: orderField.trailingAnchor, constant: 2), mid(orderClear),
            divider.leadingAnchor.constraint(equalTo: whereClear.trailingAnchor, constant: 4),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.heightAnchor.constraint(equalToConstant: Self.rowHeight),

            orderIcon.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 10), mid(orderIcon),
            orderWord.leadingAnchor.constraint(equalTo: orderIcon.trailingAnchor, constant: 6),
            orderWord.firstBaselineAnchor.constraint(equalTo: orderField.firstBaselineAnchor),
            orderField.leadingAnchor.constraint(equalTo: orderWord.trailingAnchor, constant: 6), mid(orderField),
            orderField.heightAnchor.constraint(equalToConstant: 20),
            orderClear.trailingAnchor.constraint(equalTo: searchField.leadingAnchor, constant: -6),

            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), mid(searchField),
            searchField.widthAnchor.constraint(equalToConstant: 170),

            errorRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            errorRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            errorRow.topAnchor.constraint(equalTo: topAnchor, constant: Self.rowHeight),
            errorRow.heightAnchor.constraint(equalToConstant: 18),
            errorLabel.leadingAnchor.constraint(equalTo: whereField.leadingAnchor),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: errorRow.trailingAnchor, constant: -8),
            errorLabel.topAnchor.constraint(equalTo: errorRow.topAnchor),

            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
        ])
        // WHERE gets most of the room, as in DataGrip; the share leaves out the fixed parts on each side.
        let share = whereField.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.58, constant: -135)
        share.priority = .defaultHigh
        share.isActive = true
        // ORDER BY keeps room for a couple of columns however narrow the window, so its list has a caret to sit under.
        orderField.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        whereField.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        orderField.setContentCompressionResistancePriority(.init(199), for: .horizontal)
        whereField.setContentHuggingPriority(.init(1), for: .horizontal)
        orderField.setContentHuggingPriority(.init(1), for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    private static func clearButton() -> NSButton {
        let b = NSButton()
        b.isBordered = false
        b.bezelStyle = .regularSquare
        b.image = ShellTheme.symbol("xmark.circle.fill", size: 11, weight: .regular, description: "Clear")
        b.contentTintColor = Theme.Colors.placeholderText
        b.imagePosition = .imageOnly
        b.setButtonType(.momentaryChange)
        b.widthAnchor.constraint(equalToConstant: 16).isActive = true
        b.heightAnchor.constraint(equalToConstant: 16).isActive = true
        b.setContentHuggingPriority(.required, for: .horizontal)
        // Hidden buttons keep their room, so the fields never jump as text comes and goes.
        b.alphaValue = 0
        b.isEnabled = false
        return b
    }

    private func updateClearButtons() {
        for (field, clear) in [(whereField, whereClear), (orderField, orderClear)] {
            let shown = !field.stringValue.isEmpty
            clear.alphaValue = shown ? 1 : 0
            clear.isEnabled = shown
        }
    }

    @objc private func clearTapped(_ sender: NSButton) {
        let field = sender === whereClear ? whereField : orderField
        completion.hide()
        field.stringValue = ""
        updateClearButtons()
        if field === whereField { onApplyWhere?("") } else { onApplyOrderBy?("") }
        window?.makeFirstResponder(field)
    }

    private static func icon(_ symbol: String, _ description: String) -> NSImageView {
        let v = NSImageView(image: ShellTheme.symbol(symbol, size: 11, weight: .regular, description: description) ?? NSImage())
        v.contentTintColor = Theme.Colors.placeholderText
        v.setContentHuggingPriority(.required, for: .horizontal)
        return v
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.rowHeight + (errorRow.isHidden ? 0 : 18) + 1)
    }

    // MARK: State

    func setWhere(_ text: String) {
        guard whereField.currentEditor() == nil || whereField.stringValue != text else { return }
        whereField.stringValue = text
        updateClearButtons()
    }

    func setOrderBy(_ text: String) {
        orderField.stringValue = text
        updateClearButtons()
    }

    func setSearch(_ text: String) {
        if searchField.stringValue != text { searchField.stringValue = text }
    }

    func setBuilderShown(_ shown: Bool, active: Bool) {
        builderButton.state = shown ? .on : .off
        builderButton.contentTintColor = active ? Theme.Colors.accent : nil
    }

    /// A problem with one field: red outline on it, the message under the row. Nil clears both fields.
    func showProblem(_ message: String?, inOrderBy: Bool = false) {
        whereField.showsError = message != nil && !inOrderBy
        orderField.showsError = message != nil && inOrderBy
        errorLabel.stringValue = message.map { $0.replacingOccurrences(of: "\n", with: " ") } ?? ""
        errorLabel.toolTip = message
        let hidden = message == nil
        guard errorRow.isHidden != hidden else { return }
        errorRow.isHidden = hidden
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }

    var hasProblem: Bool { !errorRow.isHidden }

    func focusWhere() {
        window?.makeFirstResponder(whereField)
        whereField.currentEditor()?.moveToEndOfDocument(nil)
    }

    // MARK: Actions

    @objc private func builderTapped() { onToggleBuilder?() }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? QueryTextField {
            updateClearButtons()
            completion.textDidChange(in: field)
            return
        }
        guard (obj.object as? NSSearchField) === searchField else { return }
        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onSearch?(self.searchField.stringValue)
            }
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if obj.object is QueryTextField { completion.hide() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if let field = control as? QueryTextField, completion.handle(selector, in: field) { return true }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if control === whereField {
                completion.record(whereField.stringValue, in: whereField)
                onApplyWhere?(whereField.stringValue)
            } else if control === orderField {
                completion.record(orderField.stringValue, in: orderField)
                onApplyOrderBy?(orderField.stringValue)
            }
            else if control === searchField {
                searchTimer?.invalidate()
                onSearch?(searchField.stringValue)
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if control === searchField, !searchField.stringValue.isEmpty { return false }
            onEscape?()
            return true
        default:
            return false
        }
    }
}
