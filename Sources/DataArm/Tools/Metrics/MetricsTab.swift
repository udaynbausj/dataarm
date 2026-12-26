import AppKit
import DataArmCore
import UniformTypeIdentifiers

/// Root view of the Metrics tab. Hands the Delete key to the board.
@MainActor
final class MetricsRootView: VisibilityView {
    var keyHandler: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }
}

/// Board list on the left, the open board on the right.
@MainActor
final class MetricsTab: NSObject, WorkspaceTabContent, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate,
    NSMenuDelegate {
    let tabTitle = "Metrics"
    var tabIcon: NSImage? { ShellTheme.symbol("chart.xyaxis.line", size: 12, description: "Metrics") }
    var hasUnsavedChanges: Bool { false }
    var view: NSView { root }

    private let context: WorkspaceContext
    private let model: MetricsModel
    private let root = MetricsRootView()

    // List
    private let listTable = NSTableView()
    private let listPlus = NSButton()
    private let listImport = NSButton(title: "Import…", target: nil, action: nil)

    // Board
    private let nameLabel = NSTextField(labelWithString: "")
    private let scopeLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(labelWithString: "")
    private let liveDot = NSView()
    private let stateLabel = NSTextField(labelWithString: "")
    private let playButton = NSButton()
    private let refreshButton = NSButton()
    private let editButton = NSButton(title: "Edit", target: nil, action: nil)
    private let addButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let inputsButton = NSButton(title: "Inputs…", target: nil, action: nil)
    private let inputsBar = NSStackView()
    private let problemStrip = ToolStatusStrip()
    private let scroll = NSScrollView()
    private let canvas = BoardCanvasView()
    private let emptyView = NSStackView()
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    private let emptyPrimary = NSButton(title: "", target: nil, action: nil)
    private let emptySecondary = NSButton(title: "", target: nil, action: nil)
    private var inputControls: [String: NSView] = [:]
    private var listIDs: [UUID] = []
    private var editor: WidgetEditorController?
    private var inputsEditor: InputsEditorController?
    private var syncingList = false

    init(context: WorkspaceContext) {
        self.context = context
        model = MetricsModel(context: context)
        super.init()
        build()
        wireModel()
        root.onVisibilityChange = { [weak self] reason in
            self?.model.setPauseReason(reason)
        }
        NotificationCenter.default.addObserver(forName: .dataArmMetricsBoardsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.model.loadBoards(select: self.model.board?.id) }
            }
        }
        root.keyHandler = { [weak self] event in self?.canvas.handleKey(event) ?? false }
        Task { await model.loadBoards() }
    }

    func tabWillClose() async -> Bool {
        await model.flushSaves()
        return true
    }

    func tabDidClose() {
        let model = self.model
        Task { await model.close() }
    }

    // MARK: Build

    private func iconButton(_ b: NSButton, symbol: String, tip: String, action: Selector) {
        b.image = ShellTheme.symbol(symbol, size: 13, weight: .regular, description: tip)
        b.bezelStyle = .texturedRounded
        b.isBordered = true
        b.toolTip = tip
        b.target = self
        b.action = action
    }

    private func build() {
        // List pane
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        listTable.addTableColumn(column)
        listTable.headerView = nil
        listTable.style = .sourceList
        listTable.rowHeight = 28
        listTable.dataSource = self
        listTable.delegate = self
        listTable.allowsEmptySelection = false
        listTable.doubleAction = #selector(renameSelected)
        listTable.target = self
        let menu = NSMenu()
        menu.delegate = self
        listTable.menu = menu
        let listScroll = NSScrollView()
        listScroll.documentView = listTable
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        listScroll.autohidesScrollers = true
        listPlus.image = ShellTheme.symbol("plus", size: 12, weight: .medium, description: "New board")
        listPlus.isBordered = false
        listPlus.target = self
        listPlus.action = #selector(showNewMenu(_:))
        listPlus.toolTip = "New board"
        listImport.bezelStyle = .inline
        listImport.isBordered = false
        listImport.font = .systemFont(ofSize: 12)
        listImport.target = self
        listImport.action = #selector(importBoard)
        let listBar = NSStackView(views: [listPlus, NSView(), listImport])
        listBar.orientation = .horizontal
        listBar.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 6, right: 12)
        let sep = NSBox()
        sep.boxType = .separator
        let listPane = NSView()
        for v in [listScroll, sep, listBar] { v.translatesAutoresizingMaskIntoConstraints = false; listPane.addSubview(v) }
        NSLayoutConstraint.activate([
            listScroll.topAnchor.constraint(equalTo: listPane.topAnchor, constant: 6),
            listScroll.leadingAnchor.constraint(equalTo: listPane.leadingAnchor), listScroll.trailingAnchor.constraint(equalTo: listPane.trailingAnchor),
            sep.topAnchor.constraint(equalTo: listScroll.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: listPane.leadingAnchor), sep.trailingAnchor.constraint(equalTo: listPane.trailingAnchor),
            listBar.topAnchor.constraint(equalTo: sep.bottomAnchor),
            listBar.leadingAnchor.constraint(equalTo: listPane.leadingAnchor), listBar.trailingAnchor.constraint(equalTo: listPane.trailingAnchor),
            listBar.bottomAnchor.constraint(equalTo: listPane.bottomAnchor),
        ])
        let listBackground = NSVisualEffectView()
        listBackground.material = .sidebar
        listBackground.blendingMode = .behindWindow
        listBackground.addSubview(listPane)
        listPane.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            listPane.topAnchor.constraint(equalTo: listBackground.topAnchor), listPane.bottomAnchor.constraint(equalTo: listBackground.bottomAnchor),
            listPane.leadingAnchor.constraint(equalTo: listBackground.leadingAnchor), listPane.trailingAnchor.constraint(equalTo: listBackground.trailingAnchor),
            listBackground.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
        ])

        // Board header
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.font = .systemFont(ofSize: 11)
        scopeLabel.textColor = .tertiaryLabelColor
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        stateLabel.font = .systemFont(ofSize: 11, weight: .medium)
        stateLabel.textColor = .secondaryLabelColor
        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 4
        liveDot.translatesAutoresizingMaskIntoConstraints = false
        liveDot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        liveDot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        iconButton(playButton, symbol: "pause.fill", tip: "Pause refreshing", action: #selector(togglePlay))
        iconButton(refreshButton, symbol: "arrow.clockwise", tip: "Refresh all (⌘R)", action: #selector(refreshAllPressed))
        editButton.setButtonType(.pushOnPushOff)
        editButton.bezelStyle = .texturedRounded
        editButton.image = ShellTheme.symbol("pencil", size: 12, description: "Edit")
        editButton.imagePosition = .imageLeading
        editButton.target = self
        editButton.action = #selector(editPressed)
        editButton.toolTip = "Move and resize cards, add widgets (⌘E)"
        addButton.addItem(withTitle: "Add Widget")
        for k in WidgetKind.allCases {
            let item = NSMenuItem(title: k.title, action: #selector(addWidgetPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = k.rawValue
            addButton.menu?.addItem(item)
        }
        addButton.isHidden = true
        inputsButton.bezelStyle = .texturedRounded
        inputsButton.target = self
        inputsButton.action = #selector(editInputs)
        inputsButton.isHidden = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [nameLabel, scopeLabel, spacer, noteLabel, liveDot, stateLabel, playButton, refreshButton,
                                         inputsButton, addButton, editButton])
        header.orientation = .horizontal
        header.spacing = 8
        header.setCustomSpacing(4, after: liveDot)
        header.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 12)

        inputsBar.orientation = .horizontal
        inputsBar.spacing = 14
        inputsBar.alignment = .centerY
        inputsBar.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 8, right: 12)
        inputsBar.isHidden = true
        problemStrip.translatesAutoresizingMaskIntoConstraints = false

        // Canvas
        canvas.autoresizingMask = [.width]
        scroll.documentView = canvas
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .windowBackgroundColor
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        // Empty state
        emptyTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        emptyDetail.font = .systemFont(ofSize: 13)
        emptyDetail.textColor = .secondaryLabelColor
        emptyDetail.alignment = .center
        emptyDetail.preferredMaxLayoutWidth = 380
        emptyPrimary.bezelStyle = .rounded
        emptyPrimary.keyEquivalent = ""
        emptyPrimary.controlSize = .large
        emptySecondary.bezelStyle = .rounded
        emptyPrimary.target = self
        emptySecondary.target = self
        let buttons = NSStackView(views: [emptyPrimary, emptySecondary])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        emptyView.setViews([emptyTitle, emptyDetail, buttons], in: .center)
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 10
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        emptyView.isHidden = true

        let boardPane = NSView()
        let boardColumn = NSStackView(views: [header, inputsBar, problemStrip, scroll])
        boardColumn.orientation = .vertical
        boardColumn.spacing = 0
        boardColumn.alignment = .leading
        boardColumn.translatesAutoresizingMaskIntoConstraints = false
        boardPane.addSubview(boardColumn)
        boardPane.addSubview(emptyView)
        NSLayoutConstraint.activate([
            boardColumn.topAnchor.constraint(equalTo: boardPane.topAnchor), boardColumn.bottomAnchor.constraint(equalTo: boardPane.bottomAnchor),
            boardColumn.leadingAnchor.constraint(equalTo: boardPane.leadingAnchor), boardColumn.trailingAnchor.constraint(equalTo: boardPane.trailingAnchor),
            emptyView.centerXAnchor.constraint(equalTo: boardPane.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo: boardPane.centerYAnchor, constant: 10),
            boardPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
        ])
        for v in [header, inputsBar, problemStrip, scroll] { v.widthAnchor.constraint(equalTo: boardColumn.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(listBackground)
        split.addArrangedSubview(boardPane)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor), split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor), split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            listBackground.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
        split.setPosition(190, ofDividerAt: 0)

        canvas.stateProvider = { [weak self] id in
            guard let self else { return (nil, false, nil) }
            return (self.model.results[id], self.model.running.contains(id), self.model.scoreBefore[id])
        }
        canvas.onCommitLayout = { [weak self] widgets in self?.model.setLayouts(widgets) }
        canvas.onEditWidget = { [weak self] id in self?.editWidget(id) }
        canvas.onCardAction = { [weak self] id, action in self?.cardAction(id, action) }
        canvas.onDeleteSelected = { [weak self] id in self?.confirmDeleteWidget(id) }
    }

    private func wireModel() {
        model.onBoardsChanged = { [weak self] in self?.boardsChanged() }
        model.onBoardChanged = { [weak self] in self?.boardChanged() }
        model.onWidgetChanged = { [weak self] id in self?.canvas.refreshCard(id) }
        model.onStateChanged = { [weak self] in self?.stateChanged() }
    }

    // MARK: Model updates

    private func boardsChanged() {
        listIDs = model.boards.map(\.id)
        syncingList = true
        listTable.reloadData()
        if let id = model.board?.id, let row = listIDs.firstIndex(of: id) {
            listTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        syncingList = false
        updateEmptyState()
        if let p = model.problem {
            problemStrip.show(p, style: .warning) { [weak self] in
                self?.model.clearProblem()
                self?.problemStrip.close()
            }
        }
    }

    private func boardChanged() {
        let board = model.board
        nameLabel.stringValue = board?.name ?? ""
        scopeLabel.stringValue = board.map { $0.connectionID == nil ? "all connections" : "this connection" } ?? ""
        canvas.reload(widgets: board?.widgets ?? [])
        rebuildInputs()
        updateEmptyState()
        stateChanged()
        scroll.isHidden = board == nil
        for v in [playButton, refreshButton, editButton] as [NSView] { v.isHidden = board == nil }
        if board == nil { liveDot.isHidden = true; stateLabel.stringValue = "" }
    }

    private func stateChanged() {
        let editing = model.editing
        canvas.editing = editing
        editButton.state = editing ? .on : .off
        editButton.contentTintColor = editing ? .controlAccentColor : nil
        addButton.isHidden = !editing || model.board == nil
        inputsButton.isHidden = !editing || model.board == nil
        playButton.image = ShellTheme.symbol(model.userPaused ? "play.fill" : "pause.fill", size: 13, description: "Play or pause")
        playButton.toolTip = model.userPaused ? "Resume refreshing" : "Pause refreshing"
        let paused = model.effectivelyPaused
        liveDot.isHidden = model.board == nil
        liveDot.layer?.backgroundColor = (paused ? NSColor.tertiaryLabelColor : NSColor.systemGreen).cgColor
        if model.userPaused {
            stateLabel.stringValue = "Paused"
        } else if model.pauseReason == .windowInBackground {
            stateLabel.stringValue = "Paused — window in background"
        } else if model.pauseReason == .tabHidden {
            stateLabel.stringValue = "Paused"
        } else {
            stateLabel.stringValue = "Live"
        }
        noteLabel.stringValue = model.loadNote ?? ""
    }

    private func updateEmptyState() {
        guard model.loaded else { emptyView.isHidden = true; return }
        if model.boards.isEmpty {
            emptyView.isHidden = false
            emptyTitle.stringValue = "No metrics boards yet"
            emptyDetail.stringValue = "A board is a grid of cards, each running one read-only query that refreshes by itself."
            emptyPrimary.title = "Create a Sample Board"
            emptyPrimary.action = #selector(createSample)
            emptySecondary.title = "New Empty Board"
            emptySecondary.action = #selector(newBoard)
            scroll.isHidden = true
        } else if let b = model.board, b.widgets.isEmpty {
            emptyView.isHidden = false
            emptyTitle.stringValue = "This board is empty"
            emptyDetail.stringValue = "Add a widget to run a query and show it as a table, a number or a chart."
            emptyPrimary.title = "Add Widget"
            emptyPrimary.action = #selector(addDefaultWidget)
            emptySecondary.title = "Create a Sample Board"
            emptySecondary.action = #selector(createSample)
            scroll.isHidden = false
        } else {
            emptyView.isHidden = true
        }
    }

    // MARK: Inputs

    private func rebuildInputs() {
        for v in inputsBar.arrangedSubviews { inputsBar.removeArrangedSubview(v); v.removeFromSuperview() }
        inputControls = [:]
        let inputs = model.board?.inputs ?? []
        inputsBar.isHidden = inputs.isEmpty
        for input in inputs {
            let l = NSTextField(labelWithString: input.label)
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
            let value = model.inputValues[input.name] ?? input.defaultValue
            let control: NSView
            switch input.kind {
            case .text:
                let f = NSTextField(string: value)
                f.controlSize = .small
                f.font = .systemFont(ofSize: 12)
                f.delegate = self
                f.identifier = NSUserInterfaceItemIdentifier(input.name)
                f.translatesAutoresizingMaskIntoConstraints = false
                f.widthAnchor.constraint(equalToConstant: 140).isActive = true
                control = f
            case .choice(let options):
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                p.controlSize = .small
                p.addItems(withTitles: options)
                p.selectItem(withTitle: value)
                p.identifier = NSUserInterfaceItemIdentifier(input.name)
                p.target = self
                p.action = #selector(choiceChanged(_:))
                control = p
            }
            inputControls[input.name] = control
            let pair = NSStackView(views: [l, control])
            pair.orientation = .horizontal
            pair.spacing = 6
            inputsBar.addArrangedSubview(pair)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let f = obj.object as? NSTextField, let name = f.identifier?.rawValue, inputControls[name] === f else { return }
        model.setInputValue(name: name, value: f.stringValue)
    }

    @objc private func choiceChanged(_ sender: NSPopUpButton) {
        guard let name = sender.identifier?.rawValue, let title = sender.titleOfSelectedItem else { return }
        model.setInputValue(name: name, value: title)
    }

    @objc private func editInputs() {
        guard let window = root.window, let board = model.board else { return }
        let c = InputsEditorController(inputs: board.inputs)
        inputsEditor = c
        c.present(on: window) { [weak self] result in
            if let result { self?.model.setInputs(result) }
            self?.inputsEditor = nil
        }
    }

    // MARK: Commands (responder chain)

    @objc func refresh(_ sender: Any?) { model.refreshAll() }

    @objc func toggleBoardEditing(_ sender: Any?) {
        guard model.board != nil else { return }
        model.editing.toggle()
    }

    @objc private func editPressed() { model.editing = editButton.state == .on }
    @objc private func refreshAllPressed() { model.refreshAll() }
    @objc private func togglePlay() { model.setUserPaused(!model.userPaused) }

    // MARK: Widgets

    @objc private func addWidgetPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let kind = WidgetKind(rawValue: raw) else { return }
        addWidget(kind)
    }

    @objc private func addDefaultWidget() {
        model.editing = true
        addWidget(.table)
    }

    private func addWidget(_ kind: WidgetKind) {
        guard let window = root.window, let board = model.board else { return }
        let w = MetricsWidget(title: "New \(kind.title.lowercased())", kind: kind, sql: "", refreshSeconds: model.defaultRefreshSeconds)
        let c = WidgetEditorController(widget: w, isNew: true, board: board, inputValues: model.inputValues, context: context)
        editor = c
        c.present(on: window) { [weak self] result in
            if let result { self?.model.addWidget(result) }
            self?.editor = nil
        }
    }

    private func editWidget(_ id: UUID) {
        guard let window = root.window, let board = model.board, let w = board.widgets.first(where: { $0.id == id }) else { return }
        let c = WidgetEditorController(widget: w, isNew: false, board: board, inputValues: model.inputValues, context: context)
        editor = c
        c.present(on: window) { [weak self] result in
            if var result {
                result.layout = w.layout
                result.id = w.id
                self?.model.updateWidget(result)
            }
            self?.editor = nil
        }
    }

    private func cardAction(_ id: UUID, _ action: CardAction) {
        switch action {
        case .refresh: model.refresh(id)
        case .edit: editWidget(id)
        case .duplicate: model.duplicateWidget(id)
        case .delete: confirmDeleteWidget(id)
        }
    }

    private func confirmDeleteWidget(_ id: UUID) {
        guard let window = root.window, let w = model.board?.widgets.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete \"\(w.title)\"?"
        alert.informativeText = "The card is removed from this board."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] r in
            if r == .alertSecondButtonReturn { self?.model.deleteWidget(id) }
        }
    }

    // MARK: Boards

    @objc private func showNewMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Board", action: #selector(newBoard), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Sample Board", action: #selector(createSample), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 2), in: sender)
    }

    @objc private func newBoard() {
        Task {
            if let b = await model.createBoard(name: uniqueName("New board")) { _ = b; renameSelected() }
        }
    }

    @objc private func createSample() {
        Task { _ = await model.createBoard(name: uniqueName("MySQL server overview"), sample: true) }
    }

    private func uniqueName(_ base: String) -> String {
        var name = base
        var n = 2
        while model.boards.contains(where: { $0.name == name }) { name = "\(base) \(n)"; n += 1 }
        return name
    }

    @objc private func renameSelected() {
        let row = listTable.selectedRow
        guard row >= 0 else { return }
        listTable.editColumn(0, row: row, with: nil, select: true)
    }

    @objc private func importBoard() {
        guard let window = root.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a DataArm board file"
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            Task { await self?.model.importBoard(from: url) }
        }
    }

    private func exportBoard(_ id: UUID) {
        guard let window = root.window, let b = model.boards.first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = b.name + ".dataarm-board.json"
        panel.message = "The file holds the board only: no connection, no passwords."
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            Task { await self?.model.exportBoard(id, to: url) }
        }
    }

    private func confirmDeleteBoard(_ id: UUID) {
        guard let window = root.window, let b = model.boards.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete the board \"\(b.name)\"?"
        alert.informativeText = "Its \(b.widgets.count) widget\(b.widgets.count == 1 ? "" : "s") are deleted too. This cannot be undone."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] r in
            if r == .alertSecondButtonReturn { Task { await self?.model.deleteBoard(id) } }
        }
    }

    // MARK: List

    func numberOfRows(in tableView: NSTableView) -> Int { listIDs.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard model.boards.indices.contains(row) else { return nil }
        let board = model.boards[row]
        let id = NSUserInterfaceItemIdentifier("boardCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = id
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            let text = NSTextField()
            text.isBordered = false
            text.drawsBackground = false
            text.isEditable = true
            text.lineBreakMode = .byTruncatingTail
            text.font = .systemFont(ofSize: 13)
            text.delegate = self
            text.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(image)
            c.addSubview(text)
            c.imageView = image
            c.textField = text
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                image.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.textField?.stringValue = board.name
        cell.imageView?.image = ShellTheme.symbol(board.connectionID == nil ? "globe" : "square.grid.2x2", size: 12,
                                                  description: board.connectionID == nil ? "All connections" : "This connection")
        cell.imageView?.contentTintColor = .secondaryLabelColor
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingList, listTable.selectedRow >= 0, listIDs.indices.contains(listTable.selectedRow) else { return }
        let id = listIDs[listTable.selectedRow]
        Task { await model.select(id) }
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        (control as? NSTextField)?.identifier != nil || !fieldEditor.string.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field.identifier == nil else { return }
        let row = listTable.row(for: field)
        guard row >= 0, listIDs.indices.contains(row) else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        let id = listIDs[row]
        if name.isEmpty || name == model.boards.first(where: { $0.id == id })?.name {
            field.stringValue = model.boards.first(where: { $0.id == id })?.name ?? ""
            return
        }
        Task { await model.renameBoard(id, to: name) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = listTable.clickedRow
        guard row >= 0, listIDs.indices.contains(row) else { return }
        let id = listIDs[row]
        func add(_ title: String, _ handler: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(runMenuHandler(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = handler
            menu.addItem(item)
        }
        let board = model.boards[row]
        add("Rename") { [weak self] in
            self?.listTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            self?.renameSelected()
        }
        add("Duplicate") { [weak self] in Task { await self?.model.duplicateBoard(id) } }
        add(board.connectionID == nil ? "Use Only on This Connection" : "Use on All Connections") { [weak self] in
            Task {
                await self?.model.select(id)
                self?.model.setBoardGlobal(board.connectionID != nil)
            }
        }
        add("Export…") { [weak self] in self?.exportBoard(id) }
        menu.addItem(.separator())
        add("Delete…") { [weak self] in self?.confirmDeleteBoard(id) }
    }

    @objc private func runMenuHandler(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    // MARK: Debug (screenshot runs)

    var debugModel: MetricsModel { model }
    func debugDump() { for l in canvas.debugDescribe() where l.contains("rows 20") || l.contains("rows 2") { print(l) }; fflush(stdout) }
    func debugEditFirstWidget(widgetIndex: Int = 0) { if let id = model.board?.widgets[safe: widgetIndex]?.id { editWidget(id) } }
    func debugScrollToBottom() {
        scroll.documentView?.scroll(NSPoint(x: 0, y: max((scroll.documentView?.frame.height ?? 0) - scroll.contentSize.height, 0)))
    }
    func debugSelectWidget(at index: Int) {
        if let id = model.board?.widgets[safe: index]?.id { canvas.select(id) }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
