import AppKit
import DataArmCore

/// Refresh choices for a widget.
enum RefreshChoice {
    static let options: [(title: String, seconds: Int?)] = [
        ("Manual", nil), ("5 s", 5), ("10 s", 10), ("30 s", 30), ("1 min", 60), ("5 min", 300), ("30 min", 1800),
    ]
    static func index(of seconds: Int?) -> Int {
        options.firstIndex { $0.seconds == seconds } ?? options.firstIndex { ($0.seconds ?? 0) >= (seconds ?? 0) } ?? 0
    }
}

/// Sheet for adding or changing one widget: title, kind, SQL, a preview run, and which columns feed it.
@MainActor
final class WidgetEditorController: NSObject, NSWindowDelegate {
    private var widget: MetricsWidget
    private let board: MetricsBoard
    private let inputValues: [String: String]
    private let context: WorkspaceContext
    private let isNew: Bool
    private let sheet: NSWindow
    private var completion: ((MetricsWidget?) -> Void)?

    private let titleField = NSTextField()
    private let kindPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let editor = SQLEditorView()
    private let completionSource: QueryCompletionSource
    private let runButton = NSButton(title: "Run", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let xPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let yButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let labelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let valuePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scorePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let detailPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let refreshPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let perSecond = NSButton(checkboxWithTitle: "Show change per second (for counters such as Questions)", target: nil, action: nil)
    private let preview = WidgetContentView()
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private var mappingRows: [NSView] = []
    private let grid = NSGridView()
    private var xRow = 0, yRow = 0, labelRow = 0, valueRow = 0, scoreRow = 0, detailRow = 0, perSecondRow = 0
    private var connection: QueryConnection?
    private var columns: [ResultColumn] = []
    private var rows: [Row] = []
    private var running = false
    private var finished = false

    init(widget: MetricsWidget, isNew: Bool, board: MetricsBoard, inputValues: [String: String], context: WorkspaceContext) {
        self.widget = widget
        self.board = board
        self.inputValues = inputValues
        self.context = context
        self.isNew = isNew
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 720),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        completionSource = QueryCompletionSource(cache: SchemaCache.shared(for: context.session),
                                                 currentDatabase: { [weak context] in context?.currentDatabase })
        super.init()
        build()
        fillControls()
    }

    func present(on window: NSWindow, completion: @escaping (MetricsWidget?) -> Void) {
        self.completion = completion
        window.beginSheet(sheet)
        if !widget.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { run() } else { editor.focus() }
    }

    // MARK: Build

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.alignment = .right
        l.textColor = .secondaryLabelColor
        return l
    }

    private func build() {
        sheet.title = isNew ? "Add Widget" : "Edit Widget"
        sheet.minSize = NSSize(width: 640, height: 560)
        sheet.isReleasedWhenClosed = false

        titleField.placeholderString = "Widget title"
        for k in WidgetKind.allCases { kindPopup.addItem(withTitle: k.title) }
        kindPopup.target = self
        kindPopup.action = #selector(kindChanged)
        for r in RefreshChoice.options { refreshPopup.addItem(withTitle: r.title) }

        editor.completionSource = completionSource
        editor.onTextChange = { [weak self] in self?.widget.sql = self?.editor.text ?? "" }
        editor.onRunCurrentStatement = { [weak self] _ in self?.run() }
        editor.onRunSelectionOrAll = { [weak self] _, _ in self?.run() }
        editor.translatesAutoresizingMaskIntoConstraints = false
        let editorBox = NSView()
        editorBox.wantsLayer = true
        editorBox.layer?.borderWidth = 0.5
        editorBox.layer?.cornerRadius = 6
        editorBox.layer?.masksToBounds = true
        editorBox.addSubview(editor)
        editorBox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            editor.topAnchor.constraint(equalTo: editorBox.topAnchor), editor.bottomAnchor.constraint(equalTo: editorBox.bottomAnchor),
            editor.leadingAnchor.constraint(equalTo: editorBox.leadingAnchor), editor.trailingAnchor.constraint(equalTo: editorBox.trailingAnchor),
            editorBox.heightAnchor.constraint(equalToConstant: 150),
        ])
        editorBox.layer?.borderColor = NSColor.separatorColor.cgColor

        runButton.bezelStyle = .rounded
        runButton.image = ShellTheme.symbol("play.fill", size: 10, description: "Run")
        runButton.imagePosition = .imageLeading
        runButton.target = self
        runButton.action = #selector(runPressed)
        runButton.toolTip = "Run the statement to preview it (⌘↩)"
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 3
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let runRow = NSStackView(views: [runButton, statusLabel])
        runRow.orientation = .horizontal
        runRow.spacing = 10
        runRow.alignment = .firstBaseline

        for p in [xPopup, labelPopup, valuePopup, scorePopup, detailPopup] {
            p.target = self
            p.action = #selector(mappingChanged)
        }
        perSecond.target = self
        perSecond.action = #selector(mappingChanged)

        grid.rowSpacing = 8
        grid.columnSpacing = 10
        func add(_ name: String, _ control: NSView) -> Int {
            grid.addRow(with: [label(name), control])
            return grid.numberOfRows - 1
        }
        _ = add("Title", titleField)
        _ = add("Kind", kindPopup)
        xRow = add("X axis", xPopup)
        yRow = add("Y values", yButton)
        labelRow = add("Label", labelPopup)
        valueRow = add("Value", valuePopup)
        scoreRow = add("Number", scorePopup)
        detailRow = add("Detail line", detailPopup)
        perSecondRow = add("", perSecond)
        _ = add("Refresh", refreshPopup)
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.setContentHuggingPriority(.required, for: .vertical)
        grid.setContentCompressionResistancePriority(.required, for: .vertical)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true

        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.wantsLayer = true
        preview.layer?.borderWidth = 0.5
        preview.layer?.cornerRadius = 6
        preview.layer?.masksToBounds = true
        preview.layer?.borderColor = NSColor.separatorColor.cgColor
        preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        preview.setContentHuggingPriority(.init(1), for: .vertical)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        cancel.keyEquivalent = "\u{1b}"
        saveButton.target = self
        saveButton.action = #selector(savePressed)
        saveButton.keyEquivalent = "\r"
        saveButton.bezelStyle = .rounded
        let spacer = NSView()
        let buttons = NSStackView(views: [spacer, cancel, saveButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let sqlLabel = NSTextField(labelWithString: "SQL (one statement that reads data; use $name for board inputs)")
        sqlLabel.font = .systemFont(ofSize: 11)
        sqlLabel.textColor = .secondaryLabelColor
        let previewLabel = NSTextField(labelWithString: "Preview")
        previewLabel.font = .systemFont(ofSize: 11)
        previewLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [grid, sqlLabel, editorBox, runRow, previewLabel, preview, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: grid)
        stack.setCustomSpacing(14, after: runRow)
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        sheet.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        for v in [editorBox, runRow, preview, buttons, sqlLabel, previewLabel] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
    }

    private func fillControls() {
        titleField.stringValue = widget.title
        kindPopup.selectItem(at: WidgetKind.allCases.firstIndex(of: widget.kind) ?? 0)
        editor.text = widget.sql
        refreshPopup.selectItem(at: RefreshChoice.index(of: widget.refreshSeconds))
        perSecond.state = widget.perSecond ? .on : .off
        updateVisibleRows()
    }

    private func updateVisibleRows() {
        let k = widget.kind
        func show(_ row: Int, _ on: Bool) { grid.row(at: row).isHidden = !on }
        show(xRow, k == .bar || k == .line)
        show(yRow, k == .bar || k == .line)
        show(labelRow, k == .pie)
        show(valueRow, k == .pie)
        show(scoreRow, k == .scoreboard)
        show(detailRow, k == .scoreboard)
        show(perSecondRow, k == .scoreboard)
    }

    // MARK: Mapping

    private func fill(_ popup: NSPopUpButton, selected: String?, allowNone: Bool = false) {
        popup.removeAllItems()
        if allowNone { popup.addItem(withTitle: "None") }
        for c in columns { popup.addItem(withTitle: c.name) }
        if let selected, columns.contains(where: { $0.name == selected }) { popup.selectItem(withTitle: selected) }
        else { popup.selectItem(at: 0) }
    }

    private func fillMapping() {
        let pick = WidgetMapping.autoPick(kind: widget.kind, columns: columns)
        func valid(_ n: String?) -> String? { n.flatMap { name in columns.contains { $0.name == name } ? name : nil } }
        var m = widget.mapping
        m.x = valid(m.x) ?? pick.x
        m.y = m.y.filter { valid($0) != nil }
        if m.y.isEmpty { m.y = pick.y }
        m.label = valid(m.label) ?? pick.label
        m.value = valid(m.value) ?? pick.value
        m.score = valid(m.score) ?? pick.score
        m.detail = valid(m.detail)
        if widget.kind == .scoreboard, m.detail == nil, widget.mapping.detail == nil { m.detail = pick.detail }
        widget.mapping = m
        fill(xPopup, selected: m.x)
        fill(labelPopup, selected: m.label)
        fill(valuePopup, selected: m.value)
        fill(scorePopup, selected: m.score)
        fill(detailPopup, selected: m.detail, allowNone: true)
        if m.detail == nil { detailPopup.selectItem(at: 0) }
        rebuildYMenu()
    }

    private func rebuildYMenu() {
        let menu = NSMenu()
        let title = NSMenuItem(title: widget.mapping.y.isEmpty ? "Choose columns" : widget.mapping.y.joined(separator: ", "),
                               action: nil, keyEquivalent: "")
        menu.addItem(title)
        for c in columns {
            let item = NSMenuItem(title: c.name, action: #selector(yToggled(_:)), keyEquivalent: "")
            item.target = self
            item.state = widget.mapping.y.contains(c.name) ? .on : .off
            menu.addItem(item)
        }
        yButton.menu = menu
        yButton.isEnabled = !columns.isEmpty
    }

    @objc private func yToggled(_ item: NSMenuItem) {
        var y = widget.mapping.y
        if let i = y.firstIndex(of: item.title) { y.remove(at: i) } else { y.append(item.title) }
        // Keep the order of the result's columns.
        widget.mapping.y = columns.map(\.name).filter { y.contains($0) }
        rebuildYMenu()
        updatePreview()
    }

    @objc private func mappingChanged() {
        func title(_ p: NSPopUpButton) -> String? { p.selectedItem?.title }
        widget.mapping.x = title(xPopup)
        widget.mapping.label = title(labelPopup)
        widget.mapping.value = title(valuePopup)
        widget.mapping.score = title(scorePopup)
        widget.mapping.detail = detailPopup.indexOfSelectedItem == 0 ? nil : title(detailPopup)
        widget.perSecond = perSecond.state == .on
        updatePreview()
    }

    @objc private func kindChanged() {
        widget.kind = WidgetKind.allCases[max(kindPopup.indexOfSelectedItem, 0)]
        // A new kind needs its own picks.
        widget.mapping = WidgetMapping()
        updateVisibleRows()
        if !columns.isEmpty { fillMapping() }
        updatePreview()
    }

    private func updatePreview() {
        guard !columns.isEmpty else { return }
        preview.show(kind: widget.kind, columns: columns, rows: rows, mapping: widget.mapping)
    }

    // MARK: Run

    @objc private func runPressed() { run() }

    private func run() {
        guard !running else { return }
        running = true
        runButton.isEnabled = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "Running…"
        let sqlText = widget.sql
        Task {
            do {
                let sql = try WidgetQuery.build(sql: sqlText, inputs: board.inputs, values: inputValues, timeLimit: .seconds(20))
                if connection == nil { connection = try await context.session.makeQueryConnection() }
                let result = try await connection!.run(sql, rowLimit: 2_000)
                columns = result.columns
                rows = result.rows
                var text = "\(result.rows.count.formatted()) row\(result.rows.count == 1 ? "" : "s") · \(WidgetCardView.durationText(result.duration))"
                if result.hitRowLimit { text += " · preview stops at 2,000 rows" }
                statusLabel.stringValue = text
                fillMapping()
                updatePreview()
            } catch {
                statusLabel.textColor = .systemRed
                statusLabel.stringValue = error.dataArmMessage
            }
            running = false
            runButton.isEnabled = true
        }
    }

    // MARK: Finish

    @objc private func cancelPressed() { finish(nil) }

    @objc private func savePressed() {
        var w = widget
        let t = titleField.stringValue.trimmingCharacters(in: .whitespaces)
        w.title = t.isEmpty ? "Untitled" : t
        w.refreshSeconds = RefreshChoice.options[max(refreshPopup.indexOfSelectedItem, 0)].seconds
        w.perSecond = w.kind == .scoreboard && perSecond.state == .on
        guard !w.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "Write a statement first."
            return
        }
        do { _ = try WidgetQuery.build(sql: w.sql, inputs: board.inputs, values: inputValues) } catch {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = error.dataArmMessage
            return
        }
        if w.kind.isChart, !columns.isEmpty {
            do { _ = try ChartData.make(kind: w.kind, columns: columns, rows: rows, mapping: w.mapping) } catch {
                statusLabel.textColor = .systemRed
                statusLabel.stringValue = error.dataArmMessage
                return
            }
        }
        finish(w)
    }

    private func finish(_ result: MetricsWidget?) {
        guard !finished else { return }
        finished = true
        let c = connection
        connection = nil
        Task { await c?.close() }
        sheet.sheetParent?.endSheet(sheet)
        sheet.orderOut(nil)
        completion?(result)
        completion = nil
    }

    // Test aid: lets the screenshot runs see the sheet with a result.
    var debugRunFinished: Bool { !running }
}
