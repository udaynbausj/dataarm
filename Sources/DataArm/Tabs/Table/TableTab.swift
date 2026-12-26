import AppKit
import DataArmCore

/// Catches ⌘F while the table tab is on screen, and hands the keyboard to the grid when the shell focuses the tab.
@MainActor
final class TableRootView: NSView {
    weak var tab: TableTab?

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.tab?.focusGrid() }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.keyCode == 36 || event.keyCode == 76,
           let responder = window?.firstResponder as? NSView, let tab, responder.isDescendant(of: tab.grid) {
            // ⌘↩ with the grid focused submits, as in DataGrip.
            tab.applyEdits(nil)
            return true
        }
        if flags == [.command, .option], event.charactersIgnoringModifiers == "c", let tab {
            tab.grid.copyColumnNames()
            return true
        }
        if flags == [.command, .option], event.charactersIgnoringModifiers == "n" {
            tab?.addRow(nil)
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "f" {
            tab?.focusWhereField()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { tab?.didAppear() }
    }
}

/// A table or view opened from the sidebar: toolbar, WHERE / ORDER BY fields, the grid with a floating pager,
/// and editing with explicit Submit.
@MainActor
final class TableTab: NSObject, WorkspaceTabContent, GridDataSource, GridViewDelegate, NSMenuItemValidation {
    let table: TableSummary
    let context: WorkspaceContext
    let engine: TableEngine

    var tabTitle: String { table.name }
    var tabIcon: NSImage? {
        ShellTheme.symbol(table.kind == .view ? "eye" : "tablecells", size: 12, description: table.kind.rawValue)
    }
    var view: NSView { root }
    var hasUnsavedChanges: Bool { engine.hasChanges }

    // Views
    let root = TableRootView()
    let toolbar = TableToolbarView()
    /// WHERE and ORDER BY: the one place the filter and the sort are written.
    let queryFields = QueryFieldsView()
    /// The condition builder, behind the toggle at the left of the WHERE row. It writes into WHERE.
    let filterBar = FilterBarView()
    let banner = TableErrorBanner()
    let grid = GridView()
    let pager = PagerPillView()
    private let pill = LoadingPill()
    private let skeleton = SkeletonRowsView()
    private(set) var builderShown = false
    /// What ⌘C copies from this grid.
    private(set) var copyFormat = TableCopyFormat.saved

    // What the grid shows. Copied out of the engine so cell reads stay cheap.
    private var rows: [Row] = []
    private var columns: [ResultColumn] = []
    private var hasEdits = false
    private var lastDirty = false

    private var layoutStore: TableLayoutStore
    private var layoutRestored = false
    private var restoringLayout = false
    private var layoutSaveTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?
    private var loadingSince: Date?
    private var observers: [NSObjectProtocol] = []
    private var debugRan = false
    private var isApplying = false
    private let handoffKey: String

    init(table: TableSummary, context: WorkspaceContext) {
        self.table = table
        self.context = context
        engine = TableEngine(table: table, session: context.session, connectionIsReadOnly: context.profile.readOnly)
        layoutStore = TableLayoutStore(profileID: context.profile.id, table: table)
        handoffKey = TableFilterHandoff.key(profileID: context.profile.id, table: table)
        super.init()
        root.tab = self
        build()
        engine.onChange = { [weak self] change in self?.handle(change) }
        // The engine asks the connection each time, so a read-only switch is seen by tabs that are already open.
        let ctx = context
        engine.readOnlyNow = { [weak ctx] in ctx?.profile.readOnly ?? true }
        engine.writeAfterReconnect = { [weak ctx] in ctx?.writeAfterReconnect ?? false }
        observe()
        updateChrome()

        if let handed = TableFilterHandoff.take(handoffKey) {
            engine.setFilters(Self.filterState(from: handed))
            filtersShownChanged()
        } else {
            engine.load()
        }
    }

    // MARK: Building

    private func build() {
        banner.isHidden = true
        banner.onRetry = { [weak self] in self?.engine.load() }
        banner.onDismiss = { [weak self] in self?.banner.isHidden = true }
        filterBar.isHidden = true
        filterBar.onApply = { [weak self] rows in self?.applyBuilder(rows) }
        filterBar.onEscape = { [weak self] in self?.focusGrid() }
        filterBar.onTabOut = { [weak self] in self?.focusGrid() }

        queryFields.onApplyWhere = { [weak self] text in self?.applyWhere(text) }
        queryFields.onApplyOrderBy = { [weak self] text in self?.applyOrderBy(text) }
        queryFields.onSearch = { [weak self] text in self?.applySearch(text) }
        queryFields.onToggleBuilder = { [weak self] in self?.toggleBuilder() }
        queryFields.onEscape = { [weak self] in self?.focusGrid() }
        queryFields.completion.columns = { [weak self] in self?.completionColumns() ?? [] }
        queryFields.completion.topValues = { [weak self] name in await self?.completionValues(of: name) }
        queryFields.completion.history = FilterHistoryStore(profileID: context.profile.id, table: table)

        toolbar.onDDL = { [weak self] in
            guard let self else { return }
            self.context.showStructure(of: self.table)
        }
        toolbar.onExport = { [weak self] in self?.exportResults(nil) }
        toolbar.onRefresh = { [weak self] in self?.refresh(nil) }
        toolbar.onStop = { [weak self] in self?.cancelQuery(nil) }
        toolbar.onAddRow = { [weak self] in self?.addRow(nil) }
        toolbar.onDeleteRow = { [weak self] in self?.deleteSelectedRows() }
        toolbar.onRevert = { [weak self] in self?.discardEdits(nil) }
        toolbar.onSubmit = { [weak self] in self?.applyEdits(nil) }
        toolbar.onPreview = { [weak self] in self?.previewPendingChanges() }
        toolbar.onCopyFormat = { [weak self] format in
            self?.copyFormat = format
            TableCopyFormat.saved = format
        }
        toolbar.makeViewMenu = { [weak self] in self?.viewMenu() ?? NSMenu() }
        toolbar.makeFormatExtras = { [weak self] in self?.formatExtras() ?? [] }
        toolbar.setFormat(copyFormat)

        pager.onFirst = { [weak self] in self?.leavePage("Loading another page") { self?.engine.goToPage(0) } }
        pager.onPrevious = { [weak self] in
            guard let self else { return }
            self.leavePage("Loading another page") { self.engine.goToPage(self.engine.paging.page - 1) }
        }
        pager.onNext = { [weak self] in
            guard let self else { return }
            self.leavePage("Loading another page") { self.engine.goToPage(self.engine.paging.page + 1) }
        }
        pager.onLast = { [weak self] in
            guard let self else { return }
            self.leavePage("Loading another page") { Task { await self.engine.goToLastPage() } }
        }
        pager.onCountTotal = { [weak self] in self?.engine.startCount() }
        pager.onPageSize = { [weak self] size in
            guard let self else { return }
            self.leavePage("Changing the page size") { self.engine.setPageSize(size) }
        }

        grid.dataSource = self
        grid.delegate = self
        grid.emptyMessage = "Loading…"

        // The pager floats over the last rows; this lets them scroll clear of it.
        grid.bottomContentInset = PagerPillView.height + 16

        let stack = NSStackView(views: [toolbar, queryFields, filterBar, banner, grid])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for v in stack.arrangedSubviews {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        grid.setContentHuggingPriority(.init(1), for: .vertical)
        grid.setContentCompressionResistancePriority(.init(1), for: .vertical)

        pill.translatesAutoresizingMaskIntoConstraints = false
        skeleton.translatesAutoresizingMaskIntoConstraints = false
        skeleton.isHidden = true
        root.addSubview(skeleton)
        root.addSubview(pill)
        pager.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pager)
        NSLayoutConstraint.activate([
            pager.centerXAnchor.constraint(equalTo: grid.centerXAnchor),
            pager.bottomAnchor.constraint(equalTo: grid.bottomAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            skeleton.leadingAnchor.constraint(equalTo: grid.leadingAnchor), skeleton.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            skeleton.topAnchor.constraint(equalTo: grid.topAnchor, constant: Theme.Grid.headerHeight),
            skeleton.bottomAnchor.constraint(equalTo: grid.bottomAnchor),
            pill.centerXAnchor.constraint(equalTo: grid.centerXAnchor),
            pill.topAnchor.constraint(equalTo: grid.topAnchor, constant: Theme.Grid.headerHeight + 12),
        ])
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .dataArmSessionReconnected, object: context.session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionReconnected() }
        })
        observers.append(center.addObserver(forName: .dataArmConnectionReadOnlyDidChange, object: context, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateChrome(); self?.publishStatus() }
        })
        observers.append(center.addObserver(forName: TableFilterHandoff.notification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let key = note.userInfo?["key"] as? String, key == self.handoffKey,
                      let filters = TableFilterHandoff.peek(key) else { return }
                self.applyFilter(Self.filterState(from: filters))
            }
        })
    }

    private static func filterState(from filters: [TableFilter]) -> FilterState {
        FilterState(rows: filters.map { FilterRow(column: $0.column, op: $0.op, value: $0.value) })
    }

    private func sessionReconnected() {
        Task {
            await engine.sessionReconnected()
            if !engine.hasChanges { engine.load(preserveView: true) }
        }
    }

    // MARK: Engine events

    private func handle(_ change: TableEngine.Change) {
        switch change {
        case .loadState: loadStateChanged()
        case .page(let preserve):
            pageArrived(preserveView: preserve)
            filtersShownChanged()
        case .paging: updatePager()
        case .structure: updateFilterColumns()
        case .edits: editsChanged()
        case .reverted:
            updateSortArrows()
            updateChrome()
            filtersShownChanged()
        }
    }

    private func loadStateChanged() {
        switch engine.loadState {
        case .loading:
            banner.isHidden = true
            if loadingSince == nil { loadingSince = Date() }
            startSpinnerTimer()
        case .idle:
            stopSpinner()
            banner.isHidden = true
            if engine.page == nil { grid.emptyMessage = "Cancelled. Press ⌘R to load the rows." }
        case .failed(let message):
            stopSpinner()
            // With a filter in force the server is most likely refusing the WHERE text: say so on the field,
            // and keep the old rows on screen. Anything else goes in the banner.
            if engine.filters.isActive {
                queryFields.showProblem(message)
            } else {
                banner.show(message)
            }
            if engine.page == nil { grid.emptyMessage = "Could not load the rows" }
        }
        updateChrome()
    }

    private func startSpinnerTimer() {
        spinnerTask?.cancel()
        spinnerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            while let self, !Task.isCancelled, self.engine.isLoading {
                self.showLoadingCues()
                self.pill.show(elapsed: Date().timeIntervalSince(self.loadingSince ?? Date()))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopSpinner() {
        spinnerTask?.cancel()
        spinnerTask = nil
        loadingSince = nil
        pill.hide()
        skeleton.isHidden = true
        grid.alphaValue = 1
    }

    /// Rows already on screen dim; a first open with no rows gets skeleton rows instead.
    private func showLoadingCues() {
        if engine.page == nil { skeleton.isHidden = false; skeleton.needsDisplay = true }
        else { grid.alphaValue = LoadingTimeline.dimmedAlpha }
    }

    private func pageArrived(preserveView: Bool) {
        guard let page = engine.page else { return }
        let clip = grid.scrollView.contentView
        let oldOrigin = clip.bounds.origin
        let first = !layoutRestored
        if first, let saved = layoutStore.load() {
            restoringLayout = true
            grid.columnWidths = saved.widths.mapValues { CGFloat($0) }
            restoringLayout = false
        }
        rows = page.rows
        columns = page.columns
        hasEdits = engine.edits?.hasChanges ?? false
        queryFields.showProblem(nil)
        grid.emptyMessage = engine.filters.isActive ? "No rows match the filter" : "No rows"
        grid.reloadData()
        if first {
            restoreSavedOrder()
            layoutRestored = true
        }
        updateSortArrows()
        if preserveView {
            let target = clip.constrainBoundsRect(NSRect(origin: oldOrigin, size: clip.bounds.size)).origin
            clip.scroll(to: target)
        } else {
            if grid.rowCount > 0 { grid.table.scrollRowToVisible(0) }
            grid.setSelection(.none, scrollToFocus: false)
        }
        grid.scrollView.reflectScrolledClipView(clip)
        updateFilterColumns()
        updateChrome()
        if root.window != nil { publishStatus() }
        if !debugRan {
            debugRan = true
            TableDebug.run(self)
        }
    }

    private func restoreSavedOrder() {
        guard let saved = layoutStore.load(), !saved.order.isEmpty else { return }
        restoringLayout = true
        defer { restoringLayout = false }
        for (target, name) in saved.order.enumerated() {
            guard let current = grid.displayColumns.firstIndex(where: { $0.resultColumn.name == name }),
                  current != target, target < grid.displayColumns.count else { continue }
            grid.table.moveColumn(current, toColumn: target)
        }
        grid.updateColumnGeometry()
        grid.redrawRows()
    }

    private func editsChanged() {
        hasEdits = engine.edits?.hasChanges ?? false
        updateChrome()
        if engine.hasChanges != lastDirty {
            lastDirty = engine.hasChanges
            context.contentDidChange(self)
        }
    }

    private func updateFilterColumns() {
        filterBar.setColumns(names: engine.columnNames, kinds: engine.kinds)
    }

    /// Header arrows and the ORDER BY text both follow the engine's sorts.
    func updateSortArrows() {
        let sorts = engine.sorts.sorts
        let text = OrderByText.text(for: sorts)
        if queryFields.orderField.stringValue != text, !(queryFields.hasProblem && queryFields.orderField.showsError) {
            queryFields.setOrderBy(text)
        }
        let primary = sorts.first.flatMap { s in columns.firstIndex { $0.name == s.column } }
        grid.setSort(column: primary, ascending: sorts.first?.ascending ?? true)
        for s in sorts.dropFirst() {
            if let tc = grid.displayColumns.first(where: { $0.resultColumn.name == s.column }) {
                tc.gridHeaderCell.sortAscending = s.ascending
            }
        }
        grid.table.headerView?.needsDisplay = true
    }

    func updateChrome() {
        updateToolbar()
        updatePager()
    }

    /// What a new row shows in a column the user has not filled in: nothing is sent for it.
    private func placeholderText(for column: Int) -> String {
        guard let def = engine.structure?.columns.first(where: { $0.name == columns[column].name }) else { return "DEFAULT" }
        if def.isAutoIncrement { return "auto" }
        if let d = def.defaultValue { return d }
        return def.isNullable ? "NULL" : "required"
    }

    private func updateToolbar() {
        toolbar.update(.init(loading: engine.isLoading || engine.isCounting, canEdit: engine.canEdit,
                             readOnlyDetail: engine.readOnlyDetail, hasSelection: grid.selectedRange != nil,
                             changeCount: engine.edits?.totalCount ?? 0))
        queryFields.setBuilderShown(builderShown, active: !engine.filters.rawMode && engine.filters.rows.contains(where: \.isActive))
    }

    private func updatePager() {
        pager.update(paging: engine.paging, counting: engine.isCounting, loadTime: engine.page?.duration,
                     readOnlyReason: engine.readOnlyReason, readOnlyDetail: engine.readOnlyDetail)
        pager.setFirstLoad(engine.page == nil && engine.isLoading)
    }

    private func publishStatus() {
        guard let page = engine.page else { return }
        let n = page.rows.count
        var text = "\(TablePaging.number(n)) \(n == 1 ? "row" : "rows") · \(TableChrome.formatDuration(page.duration))"
        if let reason = engine.readOnlyReason { text += " · " + reason }
        context.setStatusMessage(text)
    }

    /// The tab was put on screen again; the shell cleared the status bar when it left.
    func didAppear() {
        publishStatus()
        updateSelectionSummary()
    }

    // MARK: Focus, WHERE, ORDER BY, builder

    func focusGrid() {
        guard let window = root.window else { return }
        window.makeFirstResponder(grid.table)
        if grid.selection.isEmpty, grid.rowCount > 0, let column = grid.columnOrder.first {
            grid.selectCell(row: 0, column: column)
        }
    }

    /// ⌘F: type in the WHERE field.
    func focusWhereField() {
        root.layoutSubtreeIfNeeded()
        queryFields.focusWhere()
    }

    /// The WHERE text as it stands: typed, or the builder rows drawn as SQL.
    var whereText: String { WhereText.text(of: engine.filters, kinds: engine.kinds) }

    /// Return in the WHERE field. The text is sent as typed; the builder rows and header filters are kept
    /// only so they can be found in the text again.
    func applyWhere(_ text: String) {
        var state = engine.filters
        if !state.rawMode, text == WhereText.sql(for: state.rows, kinds: engine.kinds) {
            // Unchanged builder text: stay in rows mode, so the builder can still show it.
        } else {
            state.rawMode = true
            state.raw = text
        }
        applyFilter(state)
    }

    /// Return in the ORDER BY field. A name that is not a column is refused here, before anything is sent.
    @discardableResult
    func applyOrderBy(_ text: String) -> Bool {
        switch OrderByText.parse(text, columns: engine.columnNames) {
        case .failure(let problem):
            queryFields.showProblem(problem.message, inOrderBy: true)
            NSSound.beep()
            return false
        case .success(let sorts):
            if queryFields.orderField.showsError { queryFields.showProblem(nil) }
            leavePage("Sorting") { [weak self] in
                guard let self else { return }
                self.engine.setSorts(sorts)
                self.updateSortArrows()
                self.queryFields.setOrderBy(OrderByText.text(for: sorts))
            }
            return true
        }
    }

    func applySearch(_ text: String) {
        var state = engine.filters
        guard state.search != text else { return }
        state.search = text
        applyFilter(state)
    }

    func toggleBuilder() {
        builderShown.toggle()
        filterBar.isHidden = !builderShown
        if builderShown {
            updateFilterColumns()
            syncBuilder()
            root.layoutSubtreeIfNeeded()
            filterBar.focusField()
        } else if root.window?.firstResponder is NSTextView {
            focusGrid()
        }
        updateToolbar()
    }

    /// The builder shows the rows when the WHERE text is theirs; typed text cannot be turned back into rows.
    private func syncBuilder() {
        guard builderShown else { return }
        let state = engine.filters
        if WhereText.isBuilderText(state, kinds: engine.kinds) {
            filterBar.setRows(state.rows.filter(\.isActive))
            filterBar.setNote(nil)
        } else {
            filterBar.setRows([])
            filterBar.setNote("Apply replaces the typed WHERE")
        }
    }

    /// Apply in the builder: its rows become the WHERE text.
    func applyBuilder(_ rows: [FilterRow]) {
        var state = engine.filters
        state.rows = rows.filter(\.isActive)
        state.rawMode = false
        state.columnConditions = [:]
        applyFilter(state)
    }

    /// A header filter (popover, "Filter by This Value") written into the WHERE text, or taken out of it.
    func setColumnFilter(_ filter: GridColumnFilter?, column name: String) {
        guard let next = WhereText.applying(filter, column: name, to: engine.filters, kinds: engine.kinds,
                                            preferRows: builderShown) else {
            queryFields.showProblem("The condition on \(name) is inside a longer expression. Edit the WHERE text to take it out.")
            NSSound.beep()
            return
        }
        applyFilter(next)
    }

    func applyFilter(_ state: FilterState) {
        leavePage("Filtering") { [weak self] in
            guard let self else { return }
            self.engine.setFilters(state)
            self.updateToolbar()
            self.filtersShownChanged()
        }
    }

    /// The filter in force changed: the WHERE text, the search box, the builder and the header funnels follow it.
    func filtersShownChanged() {
        let state = engine.filters
        queryFields.setWhere(WhereText.text(of: state, kinds: engine.kinds))
        queryFields.setSearch(state.search)
        syncBuilder()
        grid.columnFiltersDidChange()
        updateToolbar()
    }

    // MARK: View options

    private func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View Options")
        menu.autoenablesItems = false
        func toggle(_ title: String, _ on: Bool, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        toggle("Show Types in Header", Theme.Grid.showsTypesInHeader, #selector(toggleTypes))
        toggle("Zebra Stripes", Theme.Grid.zebraStripes, #selector(toggleZebra))
        toggle("Row Numbers", Theme.Grid.showsRowNumbers, #selector(toggleRowNumbers))
        menu.addItem(.separator())
        toggle("Submit Changes Immediately", TableSubmitSettings.immediately, #selector(toggleSubmitImmediately))
        menu.addItem(.separator())
        let columnsItem = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
        columnsItem.submenu = grid.columnsMenu()
        columnsItem.isEnabled = !columns.isEmpty
        menu.addItem(columnsItem)
        return menu
    }

    @objc private func toggleTypes() {
        Theme.Grid.showsTypesInHeader.toggle()
        grid.themeSettingsChanged()
    }

    @objc private func toggleZebra() {
        Theme.Grid.zebraStripes.toggle()
        grid.themeSettingsChanged()
    }

    @objc private func toggleSubmitImmediately() {
        TableSubmitSettings.immediately.toggle()
    }

    @objc private func toggleRowNumbers() {
        Theme.Grid.showsRowNumbers.toggle()
        grid.themeSettingsChanged()
    }

    // MARK: Leaving a page with edits

    /// Runs `action` now, or after the person has dealt with unsaved edits.
    private func leavePage(_ what: String, then action: @escaping () -> Void) {
        guard engine.hasChanges else { action(); return }
        Task { if await resolvePendingEdits(what) { action() } }
    }

    /// Apply, Discard or Cancel. True when it is fine to go on.
    func resolvePendingEdits(_ what: String) async -> Bool {
        guard let edits = engine.edits, edits.hasChanges else { return true }
        // Screenshot runs quit by themselves; a question nobody can answer would hang them.
        if CommandLine.arguments.contains("--screenshot-dir") { return true }
        let choice = await TableAlerts.askPendingEdits(on: root.window, count: edits.totalCount, tableName: table.name, action: what)
        switch choice {
        case .cancel: return false
        case .discard:
            engine.mutateEdits { $0.discardAll() }
            grid.reloadData()
            return true
        case .apply: return await applyFlow()
        }
    }

    /// The Apply sheet. True when everything was saved.
    /// Submit: runs the pending changes at once in one transaction, as DataGrip does. No preview sheet;
    /// "Preview Pending Changes" shows the SQL on demand. Production asks once per session (see the gate).
    func applyFlow() async -> Bool {
        guard !isApplying, let edits = engine.edits, edits.hasChanges else { return false }
        let profile = context.profile
        if ProductionApplyGate.shared.needsConfirm(profileID: profile.id, environment: profile.environment) {
            guard let window = root.window else { return false }
            let alert = NSAlert()
            alert.messageText = "Apply \(edits.totalCount) \(edits.totalCount == 1 ? "change" : "changes") to \(profile.name)?"
            alert.informativeText = "This is a production connection."
            alert.addButton(withTitle: "Apply")
            alert.addButton(withTitle: "Cancel")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again for this connection"
            let answer = await alert.beginSheetModal(for: window)
            guard answer == .alertFirstButtonReturn else { return false }
            ProductionApplyGate.shared.confirmed(profileID: profile.id, dontAskAgain: alert.suppressionButton?.state == .on)
        }
        isApplying = true
        defer { isApplying = false }
        let start = ContinuousClock.now
        do {
            let summary = try await engine.applyEdits()
            let applied = EditApplier.Applied(summary: summary, duration: ContinuousClock.now - start)
            banner.isHidden = true
            lastApplyStatus = applied.statusText
            context.setStatusMessage(applied.statusText)
            return true
        } catch let failure as EditRunner.Failure {
            banner.show(failure.text)
            lastApplyStatus = nil
            return false
        } catch {
            banner.show(error.dataArmMessage)
            lastApplyStatus = nil
            return false
        }
    }

    /// The last successful Submit's words, for tests and the status line.
    private(set) var lastApplyStatus: String?

    /// The SQL of the pending changes, with the option to apply from there.
    func previewPendingChanges() {
        guard let edits = engine.edits, edits.hasChanges, let window = root.window else { return NSSound.beep() }
        Task {
            _ = await ApplyEditsSheet.present(on: window, tableName: table.name, edits: edits) { [engine] in
                do {
                    _ = try await engine.applyEdits()
                    return nil
                } catch let failure as EditRunner.Failure {
                    return failure
                } catch {
                    return EditRunner.Failure(statement: nil, message: error.dataArmMessage)
                }
            }
        }
    }

    // MARK: Menu commands

    @objc func refresh(_ sender: Any?) {
        leavePage("Refreshing") { [weak self] in self?.engine.refresh() }
    }

    @objc func cancelQuery(_ sender: Any?) { engine.cancel() }

    @objc func exportResults(_ sender: Any?) { presentExport() }

    @objc private func exportSelection(_ sender: Any?) { presentExport() }

    /// The scopes the sheet offers: the selected rows, the rows that match the filter, the whole table, this page.
    private func presentExport() {
        guard let window = root.window else { return }
        let query = engine.makeQuery()
        let order = query.sorts.isEmpty ? nil : query.sorts.map {
            SQLQuote.identifier($0.column) + ($0.ascending ? " ASC" : " DESC")
        }.joined(separator: ", ")
        func rowsOf(_ indexes: [Int]) -> [Row] {
            indexes.map { row in columns.indices.map { gridCell(row: row, column: $0) } }
        }
        var choices: [ExportChoice] = []
        if let range = grid.selectedRange {
            let n = range.rows.count
            choices.append(ExportChoice(title: "Selected rows (\(n.formatted()))", detail: "All columns of the \(n == 1 ? "row" : "rows") you selected",
                                        source: .rows(columns: columns, rows: rowsOf(Array(range.rows)), suggestedName: table.name)))
        }
        if engine.filters.isActive, let filter = query.whereClause {
            let count = engine.paging.exactTotal.map { "\($0.formatted()) rows" } ?? "Count not known yet"
            choices.append(ExportChoice(title: "Rows matching the current filter", detail: count,
                                        source: .table(table, filterSQL: filter, orderSQL: order)))
        }
        choices.append(ExportChoice(title: "Whole table", detail: order == nil ? "Every row" : "Every row, in the current sort order",
                                    source: .table(table, filterSQL: nil, orderSQL: order)))
        if !rows.isEmpty {
            choices.append(ExportChoice(title: "This page (\(rows.count.formatted()))", detail: "The rows shown now",
                                        source: .rows(columns: columns, rows: rowsOf(Array(rows.indices)), suggestedName: table.name)))
        }
        ExportSheet.present(on: window, sources: choices, context: context)
    }

    @objc func applyEdits(_ sender: Any?) {
        guard engine.hasChanges else { return }
        Task { _ = await applyFlow() }
    }

    @objc func discardEdits(_ sender: Any?) {
        guard let edits = engine.edits, edits.hasChanges else { return }
        Task {
            if edits.totalCount > 3, !(await TableAlerts.confirmDiscard(on: root.window, count: edits.totalCount)) { return }
            engine.mutateEdits { $0.discardAll() }
            grid.reloadData()
        }
    }

    @objc func undo(_ sender: Any?) {
        guard engine.edits?.canUndo == true else { return }
        engine.mutateEdits { $0.undo() }
        grid.reloadData()
        updateChrome()
    }

    @objc func redo(_ sender: Any?) {
        guard engine.edits?.canRedo == true else { return }
        engine.mutateEdits { $0.redo() }
        grid.reloadData()
        updateChrome()
    }

    @objc func addRow(_ sender: Any?) {
        guard engine.canEdit else { return NSSound.beep() }
        var added: Int?
        engine.mutateEdits { added = $0.addRow() }
        guard let added else { return }
        hasEdits = true
        grid.rowsAppended(count: 1)
        let newRow = rows.count + added
        if let edits = engine.edits {
            let candidates = grid.columnOrder.filter { edits.canEditCell(column: $0) }
            let column = candidates.first { !columns[$0].isAutoIncrement } ?? candidates.first
            if let column {
                grid.selectCell(row: newRow, column: column)
                // Straight into typing, as in DataGrip; placeholders show what the other cells will get.
                grid.window?.makeFirstResponder(grid.table)
                grid.beginEditing(initialText: nil)
            }
        }
        root.window?.makeFirstResponder(grid.table)
        updateChrome()
    }

    private func deleteSelectedRows() {
        guard let range = grid.selectedRange else { return }
        self.grid(grid, deleteRows: range.rowIndexes)
    }

    @objc private func copyWithHeaders(_ sender: Any?) {
        guard let range = grid.selectedRange else { return }
        copy(range, format: .tsv, includeHeader: true)
    }

    @objc private func openReferenced(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ReferenceRequest else { return }
        var filters: [TableFilter] = []
        for (i, name) in request.fk.columns.enumerated() {
            guard let column = columns.firstIndex(where: { $0.name == name }), i < request.fk.referencedColumns.count,
                  case .text(let text) = gridCell(row: request.row, column: column) else { return NSSound.beep() }
            filters.append(TableFilter(column: request.fk.referencedColumns[i], op: .equal, value: text, kind: .text))
        }
        let target = TableSummary(database: request.fk.referencedDatabase, name: request.fk.referencedTable, kind: .table)
        TableFilterHandoff.open(target, filters: filters, context: context)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(applyEdits(_:)): return engine.hasChanges
        case #selector(cancelQuery(_:)): return engine.isLoading || engine.isCounting
        case #selector(undo(_:)): return engine.edits?.canUndo == true
        case #selector(redo(_:)): return engine.edits?.canRedo == true
        case #selector(refresh(_:)), #selector(exportResults(_:)): return true
        default: return true
        }
    }

    // MARK: Closing

    func tabWillClose() async -> Bool {
        guard await resolvePendingEdits("Closing the tab") else { return false }
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        layoutSaveTask?.cancel()
        saveLayoutNow()
        stopSpinner()
        engine.onChange = nil
        return true
    }

    /// Cancelling a load and closing the connection can wait on the network, so it happens after the tab is gone.
    func tabDidClose() {
        let engine = self.engine
        Task { await engine.close() }
    }

    // MARK: GridDataSource

    var gridColumns: [ResultColumn] { columns }

    var gridRowCount: Int { rows.count + (hasEdits ? engine.edits?.insertedRowCount ?? 0 : 0) }

    func gridCell(row: Int, column: Int) -> CellValue {
        if row < rows.count {
            if hasEdits, let edits = engine.edits, edits.isCellChanged(row: row, column: column),
               let v = edits.value(row: row, column: column) { return v }
            return rows[row][column]
        }
        if let v = engine.edits?.insertedValue(insertedRow: row - rows.count, column: column) { return v }
        return .text("") // not typed yet: copies as empty; the grid draws the placeholder state instead
    }

    func gridCellState(row: Int, column: Int) -> GridCellState {
        guard hasEdits, let edits = engine.edits else { return .normal }
        if row >= rows.count {
            // Nothing typed here yet, so nothing is sent: show what the server will use instead.
            if edits.insertedValue(insertedRow: row - rows.count, column: column) == nil, edits.canEditCell(column: column),
               columns.indices.contains(column) {
                return .placeholder(placeholderText(for: column))
            }
            return .insertedRow
        }
        if edits.isRowDeleted(row) { return .deletedRow }
        return edits.isCellChanged(row: row, column: column) ? .edited : .normal
    }

    func gridCanEdit(row: Int, column: Int) -> Bool {
        guard engine.canEdit, let edits = engine.edits, edits.canEditCell(column: column) else { return false }
        return row >= rows.count || !edits.isRowDeleted(row)
    }

    // MARK: GridViewDelegate

    func gridSelectionDidChange(_ grid: GridView) {
        updateToolbar()
        updateSelectionSummary()
    }

    private var summaryGeneration = 0

    /// "SUM: 10" and "7:3" in the status bar. Big selections are summed off the main thread.
    func updateSelectionSummary() {
        summaryGeneration += 1
        let generation = summaryGeneration
        context.cycleAggregateHandler = { [weak self] in
            SelectionAggregate.remembered = SelectionAggregate.remembered.next
            self?.updateSelectionSummary()
        }
        guard let range = grid.selectedRange, let focus = grid.focusedCell else {
            context.setSelectionSummary(aggregate: nil, position: nil)
            return
        }
        let col = (grid.columnOrder.firstIndex(of: focus.column) ?? 0) + 1
        let position = "\(focus.row + 1):\(col)"
        let mode = SelectionAggregate.remembered
        let kinds = columns.map(\.kind)
        let last = min(range.rows.upperBound, rows.count - 1)
        guard range.rows.lowerBound <= last else {
            context.setSelectionSummary(aggregate: nil, position: position)
            return
        }
        let clipped = range.rows.lowerBound...last
        if clipped.count * range.columns.count > SelectionSummary.backgroundThreshold {
            context.setSelectionSummary(aggregate: "…", position: position)
            let snapshot = rows, cols = range.columns
            Task.detached(priority: .userInitiated) {
                let text = SelectionSummary.summarize(rows: snapshot, range: clipped, columns: cols, kinds: kinds, mode: mode)
                await MainActor.run { [weak self] in
                    guard let self, self.summaryGeneration == generation else { return }
                    self.context.setSelectionSummary(aggregate: text, position: position)
                }
            }
        } else {
            var texts: [String] = []
            for r in clipped {
                for c in range.columns {
                    switch gridCell(row: r, column: c) {
                    case .null: break
                    case .text(let s): texts.append(s)
                    case .bytes(let d): texts.append(String(d.count))
                    }
                }
            }
            let numeric = range.columns.allSatisfy { kinds.indices.contains($0) && SelectionSummary.isNumeric(kinds[$0]) }
            context.setSelectionSummary(aggregate: SelectionSummary.text(texts: texts, numeric: numeric, mode: mode),
                                        position: position)
        }
    }

    func grid(_ grid: GridView, didClickHeaderOf column: Int) {
        guard columns.indices.contains(column) else { return }
        let name = columns[column].name
        let additive = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        leavePage("Sorting") { [weak self] in
            guard let self else { return }
            self.engine.clickSort(column: name, additive: additive)
            self.updateSortArrows()
        }
    }

    func grid(_ grid: GridView, commitEdit value: CellValue, row: Int, column: Int) {
        guard engine.canEdit, columns.indices.contains(column) else { return }
        var value = value
        // An emptied number or date field means NULL, not an empty string the server would refuse.
        if case .text(let t) = value, t.isEmpty, columns[column].isNullable {
            switch columns[column].kind {
            case .text, .json, .enumeration, .set, .binary, .geometry, .other: break
            default: value = .null
            }
        }
        let loaded = rows.count
        engine.mutateEdits { edits in
            if row < loaded {
                edits.setValue(value, row: row, column: column)
            } else {
                edits.setInsertedValue(value, insertedRow: row - loaded, column: column)
            }
        }
        hasEdits = engine.edits?.hasChanges ?? false
        grid.reloadCells(rows: [row], columns: [column])
        if TableSubmitSettings.immediately { Task { _ = await applyFlow() } }
    }

    func grid(_ grid: GridView, setNullIn range: GridRange) {
        guard engine.canEdit else { return NSSound.beep() }
        let loaded = rows.count
        engine.mutateEdits { all in
            all.group { edits in
                for row in range.rows {
                    for column in range.columns where columns[column].isNullable && edits.canEditCell(column: column) {
                        if row < loaded {
                            edits.setValue(.null, row: row, column: column)
                        } else {
                            edits.setInsertedValue(.null, insertedRow: row - loaded, column: column)
                        }
                    }
                }
            }
        }
        hasEdits = engine.edits?.hasChanges ?? false
        grid.reloadCells(rows: range.rowIndexes, columns: IndexSet(range.columns))
    }

    func grid(_ grid: GridView, deleteRows selected: IndexSet) {
        guard engine.canEdit, let edits = engine.edits else { return NSSound.beep() }
        let loaded = rows.count
        let existing = selected.filter { $0 < loaded }
        let inserted = selected.filter { $0 >= loaded }.map { $0 - loaded }
        let restoring = !existing.isEmpty && inserted.isEmpty && existing.allSatisfy(edits.isRowDeleted)
        engine.mutateEdits { all in
            all.group { e in
                for row in existing { if restoring { e.undeleteRow(row) } else { e.deleteRow(row) } }
                for i in inserted.sorted(by: >) { e.removeInsertedRow(i) }
            }
        }
        hasEdits = engine.edits?.hasChanges ?? false
        if inserted.isEmpty { grid.reloadCells(rows: IndexSet(existing)) } else { grid.reloadData() }
    }

    func grid(_ grid: GridView, filterByValueAt row: Int, column: Int) {
        guard columns.indices.contains(column) else { return }
        let name = columns[column].name
        switch gridCell(row: row, column: column) {
        case .null: setColumnFilter(GridColumnFilter(op: .isNull), column: name)
        case .text(let t): setColumnFilter(GridColumnFilter(op: .equal, value: t), column: name)
        case .bytes: NSSound.beep()
        }
    }

    /// ⌘C in the toolbar's format. One cell, or TSV, is the plain copy the grid does by itself.
    /// ⌘C copies in the toolbar's format. The cells are read here; the text is built off the main thread.
    func grid(_ grid: GridView, copy range: GridRange) -> Bool {
        copySelection(range, format: copyFormat)
        return true
    }

    /// Above this many cells a copy says so in the status line while it works.
    static let largeCopyCells = 200_000

    func copySelection(_ range: GridRange, format: TableCopyFormat) {
        let cols = range.columns.map { columns[$0] }
        let data: [Row] = range.rows.map { row in range.columns.map { gridCell(row: row, column: $0) } }
        let numbers = range.rows.map { $0 + 1 + engine.paging.offset }
        let options = TableCopyOptions.saved
        let name = table.name
        let count = range.rows.count
        if range.cellCount > Self.largeCopyCells {
            context.setStatusMessage("Copying \(range.cellCount.formatted()) cells…")
        }
        copyTask = Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                format.render(columns: cols, rows: data, table: name, options: options, rowNumbers: numbers)
            }.value
            guard let self, !Task.isCancelled else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self.lastCopyText = text
            self.context.setStatusMessage("Copied \(count.formatted()) \(count == 1 ? "row" : "rows") as \(format.rawValue)")
        }
    }

    private(set) var copyTask: Task<Void, Never>?
    /// What the last copy put on the pasteboard, for tests.
    private(set) var lastCopyText: String?

    /// Kept for callers that want the text now (one-off formats, tests).
    func copyText(_ range: GridRange, format: TableCopyFormat) -> String {
        let cols = range.columns.map { columns[$0] }
        let data: [Row] = range.rows.map { row in range.columns.map { gridCell(row: row, column: $0) } }
        return format.render(columns: cols, rows: data, table: table.name, options: TableCopyOptions.saved,
                             rowNumbers: range.rows.map { $0 + 1 + engine.paging.offset })
    }

    func gridCopyFormats(_ grid: GridView) -> [String] { TableCopyFormat.allCases.map(\.rawValue) }

    func grid(_ grid: GridView, copy range: GridRange, as format: String) {
        guard let format = TableCopyFormat(rawValue: format) else { return }
        copySelection(range, format: format)
    }

    /// The header options and "Configure CSV Formats…" under the format dropdown.
    private func formatExtras() -> [NSMenuItem] {
        let options = TableCopyOptions.saved
        let column = NSMenuItem(title: "Add Column Header", action: #selector(toggleColumnHeader), keyEquivalent: "")
        column.state = options.addColumnHeader ? .on : .off
        column.toolTip = "Column names as the first line of TSV, CSV and Pipe. Markdown, JSON and SQL always have them."
        let row = NSMenuItem(title: "Add Row Header", action: #selector(toggleRowHeader), keyEquivalent: "")
        row.state = options.addRowHeader ? .on : .off
        let configure = NSMenuItem(title: "Configure CSV Formats…", action: #selector(configureFormats), keyEquivalent: "")
        for item in [column, row, configure] { item.target = self }
        return [column, row, .separator(), configure]
    }

    @objc private func toggleColumnHeader() { TableCopyOptions.saved.addColumnHeader.toggle() }
    @objc private func toggleRowHeader() { TableCopyOptions.saved.addRowHeader.toggle() }
    @objc private func configureFormats() { presentExport() }

    private func copy(_ range: GridRange, format: ClipboardFormat, includeHeader: Bool) {
        let cols = range.columns.map { columns[$0] }
        let data: [Row] = range.rows.map { row in range.columns.map { gridCell(row: row, column: $0) } }
        let text = format.render(columns: cols, rows: data, includeHeader: includeHeader)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private final class ReferenceRequest: NSObject {
        let fk: ForeignKeyDefinition
        let row: Int
        init(fk: ForeignKeyDefinition, row: Int) { self.fk = fk; self.row = row }
    }

    func grid(_ grid: GridView, willShowMenu menu: NSMenu, forRow row: Int?, column: Int?) {
        if let copyIndex = menu.items.firstIndex(where: { $0.title == "Copy" }) {
            let item = NSMenuItem(title: "Copy with Headers", action: #selector(copyWithHeaders(_:)), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: copyIndex + 1)
        }
        if grid.selectedRange != nil, let copyIndex = menu.items.firstIndex(where: { $0.title == "Copy with Headers" }) {
            let item = NSMenuItem(title: "Export Selection…", action: #selector(exportSelection(_:)), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: copyIndex + 1)
        }
        guard let row, let column, columns.indices.contains(column) else { return }
        if let filterIndex = menu.items.firstIndex(where: { $0.title == "Filter by This Value" }),
           let fk = engine.structure?.foreignKeys.first(where: { $0.columns.contains(columns[column].name) }) {
            let item = NSMenuItem(title: "Open Referenced Row in \(fk.referencedTable)", action: #selector(openReferenced(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ReferenceRequest(fk: fk, row: row)
            if case .null = gridCell(row: row, column: column) { item.isEnabled = false }
            menu.insertItem(item, at: filterIndex + 1)
        }
        if let edits = engine.edits, engine.canEdit, let range = grid.selectedRange,
           range.rows.allSatisfy({ $0 < rows.count && edits.isRowDeleted($0) }),
           let deleteItem = menu.items.first(where: { $0.title.hasPrefix("Delete") }) {
            deleteItem.title = range.rows.count == 1 ? "Restore Row" : "Restore \(range.rows.count.formatted()) Rows"
        }
        if let deleteItem = menu.items.first(where: { $0.title.hasPrefix("Delete") }) {
            deleteItem.isEnabled = engine.canEdit
        }
    }

    // MARK: Paste, clone, revert

    func gridAcceptsPaste(_ grid: GridView) -> Bool { engine.canEdit }

    /// ⌘V: pending edits only, one undo step, a summary in the status line.
    func gridPaste(_ grid: GridView, asNewRows: Bool) {
        guard engine.canEdit, engine.edits != nil else {
            context.setStatusMessage("Nothing pasted: \(engine.readOnlyReason ?? "this table cannot be edited here").")
            return NSSound.beep()
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return NSSound.beep() }
        let parsed = ClipboardParser.parse(text, columnNames: columns.map(\.name))
        let summary = pasteParsed(parsed, asNewRows: asNewRows)
        context.setStatusMessage(summary.statusText)
    }

    /// The paste itself, separate from the pasteboard so the self-test can drive it.
    @discardableResult
    func pasteParsed(_ parsed: ClipboardParser.Table, asNewRows: Bool) -> TablePaste.Summary {
        let selection = grid.selection
        let target = TablePaste.Target(columns: columns, displayOrder: grid.columnOrder, loadedRows: rows.count,
                                       focusRow: max(selection.focusRow, 0), focusDisplayColumn: max(selection.focusColumn, 0),
                                       selection: grid.selectedRange)
        var summary = TablePaste.Summary()
        engine.mutateEdits { edits in summary = TablePaste.apply(parsed, to: &edits, target: target, asNewRows: asNewRows) }
        hasEdits = engine.edits?.hasChanges ?? false
        grid.reloadData()
        updateChrome()
        return summary
    }

    /// ⌘D: the selected rows again as new rows (auto-increment columns left to the server).
    func gridDuplicateRows(_ grid: GridView) {
        guard engine.canEdit, let range = grid.selectedRange else { return NSSound.beep() }
        var added = 0
        engine.mutateEdits { all in
            all.group { e in
                for row in range.rows {
                    guard let n = e.addRow() else { continue }
                    added += 1
                    for column in columns.indices where e.canEditCell(column: column) && !columns[column].isAutoIncrement {
                        e.setInsertedValue(gridCell(row: row, column: column), insertedRow: n, column: column)
                    }
                }
            }
        }
        hasEdits = engine.edits?.hasChanges ?? false
        grid.reloadData()
        updateChrome()
        context.setStatusMessage("Cloned \(added) \(added == 1 ? "row" : "rows")")
    }

    /// ⌥⌘Z: the selected cells back to what was loaded.
    func gridRevertCells(_ grid: GridView) {
        guard let range = grid.selectedRange, engine.edits != nil else { return NSSound.beep() }
        let loaded = rows
        engine.mutateEdits { all in
            all.group { e in
                for row in range.rows where row < loaded.count {
                    for column in range.columns where e.isCellChanged(row: row, column: column) {
                        e.setValue(loaded[row][column], row: row, column: column)
                    }
                }
            }
        }
        hasEdits = engine.edits?.hasChanges ?? false
        grid.reloadCells(rows: range.rowIndexes, columns: IndexSet(range.columns))
        updateChrome()
    }

    // MARK: Column popover

    func gridColumnFeatures(_ grid: GridView) -> GridColumnFeatures { [.sort, .filter, .topValues] }

    func grid(_ grid: GridView, filterFor column: Int) -> GridColumnFilter? {
        guard columns.indices.contains(column) else { return nil }
        return WhereText.gridFilter(column: columns[column].name, in: engine.filters, kinds: engine.kinds)
    }

    func grid(_ grid: GridView, applyFilter filter: GridColumnFilter, forColumn column: Int) {
        guard columns.indices.contains(column) else { return }
        setColumnFilter(filter, column: columns[column].name)
    }

    func grid(_ grid: GridView, clearFilterForColumn column: Int) {
        guard columns.indices.contains(column) else { return }
        setColumnFilter(nil, column: columns[column].name)
    }

    func grid(_ grid: GridView, requestSort ascending: Bool?, column: Int, additive: Bool) {
        guard columns.indices.contains(column) else { return }
        let name = columns[column].name
        leavePage("Sorting") { [weak self] in
            guard let self else { return }
            self.engine.setSort(column: name, ascending: ascending, additive: additive)
            self.updateSortArrows()
        }
    }

    func grid(_ grid: GridView, topValuesFor column: Int) async -> [GridTopValue]? {
        guard columns.indices.contains(column) else { return nil }
        let name = columns[column].name
        // Every other condition in force, but not this column's own, so its other values still show.
        let others = WhereText.applying(nil, column: name, to: engine.filters, kinds: engine.kinds)
        return await engine.topValues(column: name, others: others)
    }

    // MARK: WHERE / ORDER BY suggestions

    /// The table's columns for the field suggestions: from the structure (ENUM members, keys), else the page.
    func completionColumns() -> [FragmentColumn] {
        if let structure = engine.structure {
            return structure.columns.sorted { $0.position < $1.position }.map {
                FragmentColumn(name: $0.name, type: $0.columnType, kind: $0.kind, isPrimaryKey: $0.isPrimaryKey,
                               allowedValues: $0.allowedValues)
            }
        }
        return columns.map { FragmentColumn(name: $0.name, type: $0.typeName.lowercased(), kind: $0.kind, isPrimaryKey: $0.isPrimaryKey) }
    }

    /// The column's most frequent values as SQL, from the same query as the header popover's top values.
    func completionValues(of name: String) async -> [String]? {
        guard let kind = engine.kinds[name], TableEngine.topValuesMakeSense(for: kind) else { return nil }
        let others = WhereText.applying(nil, column: name, to: engine.filters, kinds: engine.kinds)
        guard let top = await engine.topValues(column: name, others: others) else { return nil }
        return top.compactMap { $0.value == .null ? nil : SQLQuote.literal($0.value, kind: kind) }
    }

    func gridColumnLayoutDidChange(_ grid: GridView) {
        guard !restoringLayout else { return }
        layoutSaveTask?.cancel()
        layoutSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveLayoutNow()
        }
    }

    private func saveLayoutNow() {
        guard layoutRestored, !grid.displayColumns.isEmpty else { return }
        var widths: [String: Double] = [:]
        for (name, w) in grid.columnWidths { widths[name] = Double(w) }
        let order = grid.displayColumns.map(\.resultColumn.name)
        layoutStore.save(.init(widths: widths, order: order))
    }
}
