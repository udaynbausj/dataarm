import AppKit
import DataArmCore

/// A one-line message under the controls: a kill result or a read error, with an optional button.
@MainActor
final class ToolStatusStrip: NSView {
    enum Style { case good, warning, error }

    private let label = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "", target: nil, action: nil)
    private let dismiss = NSButton(title: "", target: nil, action: nil)
    private var handler: (() -> Void)?
    private var style = Style.good
    private var hideTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        label.font = .systemFont(ofSize: 12)
        label.maximumNumberOfLines = 4
        label.lineBreakMode = .byWordWrapping
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        action.bezelStyle = .rounded
        action.controlSize = .small
        action.target = self
        action.action = #selector(runAction)
        dismiss.isBordered = false
        dismiss.image = ShellTheme.symbol("xmark", size: 10, weight: .semibold, description: "Dismiss")
        dismiss.contentTintColor = .secondaryLabelColor
        dismiss.target = self
        dismiss.action = #selector(close)
        let stack = NSStackView(views: [label, action, dismiss])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, style: Style, actionTitle: String? = nil, autoHide: Bool = false, handler: (() -> Void)? = nil) {
        self.style = style
        label.stringValue = text
        action.title = actionTitle ?? ""
        action.isHidden = actionTitle == nil
        self.handler = handler
        isHidden = false
        needsDisplay = true
        updateLayer()
        hideTask?.cancel()
        if autoHide {
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                if !Task.isCancelled { self?.isHidden = true }
            }
        }
    }

    @objc private func runAction() { handler?() }
    @objc func close() { hideTask?.cancel(); isHidden = true }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let base: NSColor
        switch style {
        case .good: base = .systemGreen
        case .warning: base = .systemOrange
        case .error: base = .systemRed
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = base.withAlphaComponent(0.14).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { updateLayer() }
}

/// Shows the full statement of the selected process.
@MainActor
final class ProcessDetailView: NSView {
    private let header = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let textView = NSTextView()
    private var statement = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        header.font = .systemFont(ofSize: 11, weight: .medium)
        header.textColor = .secondaryLabelColor
        header.lineBreakMode = .byTruncatingTail
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyStatement)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = Theme.Fonts.cell
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let line = NSBox()
        line.boxType = .separator

        let top = NSStackView(views: [header, copyButton])
        top.orientation = .horizontal
        top.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 10)
        for v in [line, top, scroll] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: topAnchor), line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            top.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 6),
            top.leadingAnchor.constraint(equalTo: leadingAnchor), top.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        show(nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: ProcessRow?) {
        guard let row else {
            header.stringValue = "Select a process to see its full statement"
            statement = ""
            textView.string = ""
            copyButton.isEnabled = false
            return
        }
        var parts = ["Id \(row.id)", row.user]
        if let db = row.database { parts.append(db) }
        parts.append(ProcessList.humanDuration(seconds: row.seconds))
        if let state = row.state { parts.append(state) }
        header.stringValue = parts.joined(separator: " · ")
        statement = row.info ?? ""
        if statement.isEmpty {
            textView.string = row.isSleeping ? "Sleeping. No statement is running." : "No statement."
            textView.textColor = .tertiaryLabelColor
        } else {
            textView.string = statement
            textView.textColor = .labelColor
        }
        copyButton.isEnabled = !statement.isEmpty
    }

    @objc private func copyStatement() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(statement, forType: .string)
    }
}

@MainActor
final class ProcessListTab: NSObject, WorkspaceTabContent, GridDataSource, GridViewDelegate, NSSearchFieldDelegate,
    NSMenuItemValidation {
    let tabTitle = "Processes"
    var tabIcon: NSImage? { ShellTheme.symbol("list.bullet.rectangle.portrait", size: 12, description: "Processes") }
    var hasUnsavedChanges: Bool { false }
    var view: NSView { root }

    private let context: WorkspaceContext
    private let model: ProcessListModel
    private let root = VisibilityView()
    private let grid = GridView(frame: .zero)
    private let decorations: ProcessRowDecorations
    private let detail = ProcessDetailView()
    private let strip = ToolStatusStrip()

    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let autoCheck = NSButton(checkboxWithTitle: "Auto-refresh", target: nil, action: nil)
    private let intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let lockLabel = NSTextField(labelWithString: "This connection is read-only")
    private let killQueryButton = NSButton(title: "Kill Query…", target: nil, action: nil)
    private let killConnectionButton = NSButton(title: "Kill Connection…", target: nil, action: nil)
    private let sleepCheck = NSButton(checkboxWithTitle: "Hide sleeping", target: nil, action: nil)
    private let myUserCheck = NSButton(checkboxWithTitle: "Only my user", target: nil, action: nil)
    private let searchField = NSSearchField()

    private var spinnerTask: Task<Void, Never>?
    private var suppressSelection = false
    private var sizedColumns = false
    private var showingError = false
    private let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    init(context: WorkspaceContext) {
        self.context = context
        model = ProcessListModel(context: context)
        decorations = ProcessRowDecorations(grid: grid)
        super.init()
        build()
        model.onChange = { [weak self] in self?.modelChanged() }
        root.onVisibilityChange = { [weak self] reason in self?.model.isActive = reason == nil }
        model.start()
        modelChanged()
        // The first read happens as soon as the view reaches a window.
    }

    // MARK: Build

    private func build() {
        root.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.bezelStyle = .rounded
        refreshButton.image = ShellTheme.symbol("arrow.clockwise", size: 12, description: "Refresh")
        refreshButton.imagePosition = .imageLeading
        refreshButton.target = self
        refreshButton.action = #selector(refresh(_:))
        refreshButton.toolTip = "Refresh (⌘R)"
        autoCheck.target = self
        autoCheck.action = #selector(autoChanged(_:))
        autoCheck.state = model.autoRefresh ? .on : .off
        for s in ProcessListModel.intervals { intervalPopup.addItem(withTitle: "\(s) s") }
        intervalPopup.selectItem(at: ProcessListModel.intervals.firstIndex(of: model.interval) ?? 1)
        intervalPopup.target = self
        intervalPopup.action = #selector(intervalChanged(_:))
        intervalPopup.controlSize = .small
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        lockLabel.font = .systemFont(ofSize: 11)
        lockLabel.textColor = .secondaryLabelColor
        lockLabel.isHidden = model.killBlockedReason == nil
        for b in [killQueryButton, killConnectionButton] {
            b.bezelStyle = .rounded
            b.target = self
            b.isEnabled = false
        }
        killQueryButton.action = #selector(killQuery(_:))
        killConnectionButton.action = #selector(killConnection(_:))
        killQueryButton.toolTip = "Stop the selected statements. The connections stay."
        killConnectionButton.toolTip = "Close the selected connections."

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let controls = NSStackView(views: [refreshButton, autoCheck, intervalPopup, spinner, statusLabel, spacer, lockLabel,
                                           killQueryButton, killConnectionButton])
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 4, right: 12)

        sleepCheck.state = .on
        sleepCheck.target = self
        sleepCheck.action = #selector(filterChanged(_:))
        myUserCheck.target = self
        myUserCheck.action = #selector(filterChanged(_:))
        searchField.placeholderString = "Search user, host, db, statement"
        searchField.delegate = self
        searchField.controlSize = .regular
        let filters = NSStackView(views: [sleepCheck, myUserCheck, searchField])
        filters.orientation = .horizontal
        filters.spacing = 14
        filters.edgeInsets = NSEdgeInsets(top: 2, left: 12, bottom: 8, right: 12)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        grid.dataSource = self
        grid.delegate = self
        grid.emptyMessage = "Nothing is running"
        grid.translatesAutoresizingMaskIntoConstraints = false
        decorations.tint = { [weak self] row in self?.tint(forRow: row) }
        decorations.tagged = { [weak self] row in
            guard let self, self.model.visible.indices.contains(row) else { return false }
            return self.model.isOwn(self.model.visible[row].id)
        }
        decorations.translatesAutoresizingMaskIntoConstraints = false
        let gridHolder = NSView()
        gridHolder.translatesAutoresizingMaskIntoConstraints = false
        gridHolder.addSubview(grid)
        gridHolder.addSubview(decorations, positioned: .above, relativeTo: grid)
        for v in [grid, decorations] {
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: gridHolder.topAnchor), v.bottomAnchor.constraint(equalTo: gridHolder.bottomAnchor),
                v.leadingAnchor.constraint(equalTo: gridHolder.leadingAnchor), v.trailingAnchor.constraint(equalTo: gridHolder.trailingAnchor),
            ])
        }
        detail.translatesAutoresizingMaskIntoConstraints = false
        strip.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView(views: [controls, filters, strip, gridHolder, detail])
        column.orientation = .vertical
        column.spacing = 0
        column.alignment = .leading
        column.distribution = .fill
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: root.topAnchor), column.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor), column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            detail.heightAnchor.constraint(equalToConstant: 132),
        ])
        for v in [controls, filters, strip, gridHolder, detail] {
            v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        gridHolder.setContentHuggingPriority(.defaultLow, for: .vertical)
        gridHolder.setContentCompressionResistancePriority(.init(100), for: .vertical)
    }

    // MARK: Updating the view

    private func modelChanged() {
        autoCheck.state = model.autoRefresh ? .on : .off
        intervalPopup.isEnabled = model.autoRefresh

        if model.isRefreshing {
            if spinnerTask == nil {
                // Only show motion when a read takes longer than 150 ms.
                spinnerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, self.model.isRefreshing else { return }
                    self.spinner.startAnimation(nil)
                }
            }
        } else {
            spinnerTask?.cancel()
            spinnerTask = nil
            spinner.stopAnimation(nil)
        }

        if let error = model.errorMessage {
            strip.show("Could not read the process list. \(error)", style: .error, actionTitle: "Retry") { [weak self] in
                self?.model.refresh()
            }
            showingError = true
        } else if showingError {
            showingError = false
            strip.close()
        }

        if let updated = model.lastUpdated, let snap = model.snapshot {
            statusLabel.stringValue = "Updated \(timeFormat.string(from: updated)) · \(model.visible.count) of \(snap.rows.count) shown"
        } else {
            statusLabel.stringValue = model.isRefreshing ? "Reading…" : ""
        }
        grid.emptyMessage = model.snapshot == nil ? "" : emptyText()
        reloadGrid()
        updateKillButtons()
    }

    private func emptyText() -> String {
        if model.hideSleeping && (model.snapshot?.rows.contains { $0.isSleeping } ?? false) {
            return "Nothing is running. Sleeping connections are hidden."
        }
        return "No processes match"
    }

    private func reloadGrid() {
        let ids = Set(selectedRows().map(\.id))
        let focusID = focusedRow()?.id
        let focusColumn = max(grid.selection.focusColumn, 0)
        suppressSelection = true
        grid.setSort(column: model.sortColumn.rawValue, ascending: model.sortAscending)
        grid.reloadData()
        if !sizedColumns, !model.visible.isEmpty || model.snapshot != nil {
            sizedColumns = true
            grid.columnWidths = ["Id": 64, "": 78, "User": 112, "Host": 136, "db": 96, "Command": 78, "Time": 84,
                                 "State": 120, "Info": 520]
            decorations.tagColumn = grid.displayIndexOfColumn.indices.contains(ProcessListModel.Column.app.rawValue)
                ? grid.displayIndexOfColumn[ProcessListModel.Column.app.rawValue] : Int.max
        }
        if !ids.isEmpty {
            let indices = model.visible.indices.filter { ids.contains(model.visible[$0].id) }
            if let lo = indices.min(), let hi = indices.max() {
                if indices.count > 1 && hi - lo + 1 == indices.count {
                    grid.setSelection(GridSelection(focusRow: lo, focusColumn: 0, anchorRow: hi, anchorColumn: 0,
                                                    isWholeRows: true), scrollToFocus: false)
                } else {
                    let f = focusID.flatMap { id in model.visible.firstIndex { $0.id == id } } ?? lo
                    grid.setSelection(.cell(f, min(focusColumn, max(grid.displayColumns.count - 1, 0))), scrollToFocus: false)
                }
            }
        }
        suppressSelection = false
        decorations.needsDisplay = true
        detail.show(focusedRow())
    }

    private func tint(forRow row: Int) -> NSColor? {
        guard model.visible.indices.contains(row) else { return nil }
        let t = model.visible[row].seconds
        // Only statements people wait for. Sleeping connections and server daemons are old by nature.
        guard ["Query", "Execute"].contains(model.visible[row].command) else { return nil }
        if t > ProcessListModel.redAfter { return Theme.Colors.deletedRow }
        if t > ProcessListModel.amberAfter { return Theme.Colors.dynamic(light: NSColor.systemOrange.withAlphaComponent(0.13),
                                                                         dark: NSColor.systemOrange.withAlphaComponent(0.16)) }
        return nil
    }

    private func selectedRows() -> [ProcessRow] {
        guard !grid.selection.isEmpty else { return [] }
        let range = grid.selection.rowRange
        return range.compactMap { model.visible.indices.contains($0) ? model.visible[$0] : nil }
    }

    private func focusedRow() -> ProcessRow? {
        guard !grid.selection.isEmpty, model.visible.indices.contains(grid.selection.focusRow) else { return nil }
        return model.visible[grid.selection.focusRow]
    }

    private func updateKillButtons() {
        let blocked = model.killBlockedReason
        lockLabel.isHidden = blocked == nil
        let targets = model.killable(selectedRows())
        let enabled = blocked == nil && !targets.isEmpty && !model.isKilling
        killQueryButton.isEnabled = enabled
        killConnectionButton.isEnabled = enabled
        let tip = blocked
        killQueryButton.toolTip = tip ?? "Stop the selected statements. The connections stay."
        killConnectionButton.toolTip = tip ?? "Close the selected connections."
    }

    // MARK: Actions

    @objc func refresh(_ sender: Any?) { model.refresh() }

    @objc private func autoChanged(_ sender: NSButton) { model.autoRefresh = sender.state == .on }

    @objc private func intervalChanged(_ sender: NSPopUpButton) {
        model.interval = ProcessListModel.intervals[max(sender.indexOfSelectedItem, 0)]
    }

    @objc private func filterChanged(_ sender: Any?) {
        model.hideSleeping = sleepCheck.state == .on
        model.onlyMyUser = myUserCheck.state == .on
    }

    func controlTextDidChange(_ obj: Notification) { model.search = searchField.stringValue }

    @objc private func killQuery(_ sender: Any?) { requestKill(.query) }
    @objc private func killConnection(_ sender: Any?) { requestKill(.connection) }

    private func requestKill(_ mode: ProcessKillMode) {
        guard let window = root.window, model.killBlockedReason == nil else { return }
        let rows = model.killable(selectedRows())
        guard !rows.isEmpty else { return }
        ProcessKillConfirm.present(rows: rows, mode: mode, ownIDs: model.snapshot?.ownIDs ?? [], on: window) { [weak self] ok in
            guard ok, let self else { return }
            Task {
                let results = await self.model.kill(rows, mode: mode)
                self.showKillResults(results)
            }
        }
    }

    private func showKillResults(_ results: [ProcessKillResult]) {
        let failed = results.filter { !$0.succeeded }
        if failed.isEmpty {
            strip.show(results.count == 1 ? "Killed \(results[0].id)." : "Killed \(results.count) connections.",
                       style: .good, autoHide: true)
        } else {
            let lines = failed.map { "\($0.id): \($0.error ?? "failed")" }.joined(separator: "\n")
            let done = results.count - failed.count
            strip.show((done > 0 ? "\(done) killed, \(failed.count) failed.\n" : "Could not kill.\n") + lines, style: .warning)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { true }

    func tabWillClose() async -> Bool {
        spinnerTask?.cancel()
        return true
    }

    func tabDidClose() {
        let model = self.model
        Task { await model.close() }
    }

    // MARK: Grid

    var gridColumns: [ResultColumn] {
        ProcessListModel.Column.allCases.map {
            ResultColumn(name: $0.title, typeName: "", kind: $0.kind)
        }
    }
    var gridRowCount: Int { model.visible.count }
    func gridCell(row: Int, column: Int) -> CellValue {
        ProcessListModel.Column(rawValue: column).map { model.cell(row: row, column: $0) } ?? .null
    }
    func gridCellState(row: Int, column: Int) -> GridCellState { .normal }
    func gridCanEdit(row: Int, column: Int) -> Bool { false }

    func gridSelectionDidChange(_ grid: GridView) {
        guard !suppressSelection else { return }
        detail.show(focusedRow())
        updateKillButtons()
    }

    func grid(_ grid: GridView, didClickHeaderOf column: Int) {
        guard let c = ProcessListModel.Column(rawValue: column) else { return }
        model.setSort(c)
    }

    func grid(_ grid: GridView, willShowMenu menu: NSMenu, forRow row: Int?, column: Int?) {
        menu.addItem(.separator())
        let reason = model.killBlockedReason
        let canKill = reason == nil && !model.killable(selectedRows()).isEmpty
        let q = NSMenuItem(title: reason == nil ? "Kill Query…" : "Kill Query (read-only connection)",
                           action: #selector(killQuery(_:)), keyEquivalent: "")
        let c = NSMenuItem(title: reason == nil ? "Kill Connection…" : "Kill Connection (read-only connection)",
                           action: #selector(killConnection(_:)), keyEquivalent: "")
        for item in [q, c] {
            item.target = self
            item.isEnabled = canKill
            menu.addItem(item)
        }
        let copy = NSMenuItem(title: "Copy Statement", action: #selector(copyStatement(_:)), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = !(focusedRow()?.info ?? "").isEmpty
        menu.addItem(copy)
    }

    @objc private func copyStatement(_ sender: Any?) {
        guard let info = focusedRow()?.info else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info, forType: .string)
    }

    // MARK: Debug

    /// Selects the row running `needle`, for the screenshot runs.
    func debugSelect(containing needle: String) {
        if let i = model.visible.firstIndex(where: { ($0.info ?? "").contains(needle) }) {
            grid.setSelection(.cell(i, 0), scrollToFocus: true)
            detail.show(model.visible[i])
            updateKillButtons()
        }
    }

    func debugRequestKill() { requestKill(.query) }
    var debugModel: ProcessListModel { model }
}
