import AppKit
import DataArmCore

/// Read-only view of one table: columns, indexes, foreign keys and the CREATE statement.
@MainActor
final class StructureTab: NSObject, WorkspaceTabContent {
    let tabTitle: String
    var hasUnsavedChanges: Bool { false }
    var tabIcon: NSImage? { ShellTheme.symbol("list.bullet.rectangle", size: 12, description: "Structure") }
    var view: NSView { root }

    private let table: TableSummary
    private let context: WorkspaceContext
    private let root: StructureRootView
    private var loadTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?
    private var structure: TableStructure?

    // Header
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let commentLabel = NSTextField(labelWithString: "")
    private let openButton = NSButton(title: "Open Data", target: nil, action: nil)
    private let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    private let cornerSpinner = NSProgressIndicator()
    private let segments = NSSegmentedControl(labels: ["Columns", "Indexes", "Foreign Keys", "DDL"],
                                              trackingMode: .selectOne, target: nil, action: nil)

    // Pages
    private let content = NSView()
    private let columnsList = StructureListView(
        columns: [
            StructureColumn(id: "pos", title: "#", width: 44, minWidth: 34, alignment: .right),
            StructureColumn(id: "name", title: "Name", width: 190, reservesIcon: true),
            StructureColumn(id: "type", title: "Type", width: 210),
            StructureColumn(id: "null", title: "Nullable", width: 66),
            StructureColumn(id: "default", title: "Default", width: 180),
            StructureColumn(id: "extra", title: "Extra", width: 150),
            StructureColumn(id: "collation", title: "Collation", width: 150),
            StructureColumn(id: "comment", title: "Comment", width: 200, minWidth: 80),
        ], emptyText: "No columns")
    private let indexesList = StructureListView(
        columns: [
            StructureColumn(id: "name", title: "Name", width: 190, reservesIcon: true),
            StructureColumn(id: "columns", title: "Columns", width: 300),
            StructureColumn(id: "unique", title: "Unique", width: 70),
            StructureColumn(id: "type", title: "Type", width: 90, minWidth: 60),
        ], emptyText: "No indexes")
    private let keysList = StructureListView(
        columns: [
            StructureColumn(id: "name", title: "Name", width: 220),
            StructureColumn(id: "ref", title: "Columns → References", width: 330),
            StructureColumn(id: "update", title: "On Update", width: 110),
            StructureColumn(id: "delete", title: "On Delete", width: 110, minWidth: 80),
        ], emptyText: "No foreign keys")
    private let ddlView = SQLEditorView()
    private let ddlPage = NSView()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private var copyResetTask: Task<Void, Never>?

    // States
    private let loadingBox = NSStackView()
    private let loadingSpinner = NSProgressIndicator()
    private let errorBox = NSStackView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)

    init(table: TableSummary, context: WorkspaceContext) {
        self.table = table
        self.context = context
        self.tabTitle = table.name
        self.root = StructureRootView()
        super.init()
        build()
        root.onRefresh = { [weak self] in self?.load() }
        root.onExport = { [weak self] in self?.export() }
        load()
    }

    func tabWillClose() async -> Bool {
        loadTask?.cancel()
        spinnerTask?.cancel()
        copyResetTask?.cancel()
        return true
    }

    // MARK: Build

    private func build() {
        nameLabel.stringValue = table.name
        nameLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commentLabel.font = .systemFont(ofSize: 12)
        commentLabel.textColor = .tertiaryLabelColor
        commentLabel.lineBreakMode = .byTruncatingTail
        commentLabel.isHidden = true
        commentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateDetail(from: table)

        let titles = NSStackView(views: [nameLabel, detailLabel, commentLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        openButton.image = ShellTheme.symbol("tablecells", size: 12, description: nil)
        openButton.imagePosition = .imageLeading
        openButton.target = self
        openButton.action = #selector(openData)
        exportButton.image = ShellTheme.symbol("square.and.arrow.up", size: 12, description: nil)
        exportButton.imagePosition = .imageLeading
        exportButton.target = self
        exportButton.action = #selector(exportTapped)
        for b in [openButton, exportButton] {
            b.bezelStyle = .rounded
            b.controlSize = .regular
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        if table.kind == .view { openButton.toolTip = "Open the view's rows" }

        cornerSpinner.style = .spinning
        cornerSpinner.controlSize = .small
        cornerSpinner.isDisplayedWhenStopped = false
        cornerSpinner.isHidden = true
        cornerSpinner.translatesAutoresizingMaskIntoConstraints = false

        let buttons = NSStackView(views: [cornerSpinner, openButton, exportButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.alignment = .centerY
        buttons.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        titles.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titles)
        header.addSubview(buttons)

        segments.segmentStyle = .automatic
        segments.selectedSegment = 0
        segments.target = self
        segments.action = #selector(segmentChanged)
        segments.translatesAutoresizingMaskIntoConstraints = false
        segments.setWidth(96, forSegment: 0)
        segments.setWidth(96, forSegment: 1)
        segments.setWidth(116, forSegment: 2)
        segments.setWidth(70, forSegment: 3)

        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false
        for page in [columnsList, indexesList, keysList, ddlPage] {
            page.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: content.topAnchor),
                page.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
        }
        buildDDLPage()
        buildStates()

        root.addSubview(header)
        root.addSubview(segments)
        root.addSubview(line)
        root.addSubview(content)
        root.addSubview(loadingBox)
        root.addSubview(errorBox)
        let m = ShellTheme.Spacing.l
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            titles.topAnchor.constraint(equalTo: header.topAnchor),
            titles.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            titles.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -m),
            buttons.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: header.topAnchor, constant: 2),

            segments.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            segments.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),

            line.topAnchor.constraint(equalTo: segments.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            content.topAnchor.constraint(equalTo: line.bottomAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            loadingBox.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            loadingBox.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -10),
            errorBox.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            errorBox.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -10),
            errorBox.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -64),
        ])
        showPage(0)
        content.isHidden = true
    }

    private func buildDDLPage() {
        ddlView.isEditable = false
        // The line-number ruler draws a hairline; keep it inside this page.
        ddlPage.wantsLayer = true
        ddlPage.layer?.masksToBounds = true
        ddlView.translatesAutoresizingMaskIntoConstraints = false
        ddlPage.addSubview(ddlView)

        copyButton.image = ShellTheme.symbol("doc.on.doc", size: 11, description: nil)
        copyButton.imagePosition = .imageLeading
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyDDL)
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        ddlPage.addSubview(copyButton)
        NSLayoutConstraint.activate([
            ddlView.topAnchor.constraint(equalTo: ddlPage.topAnchor),
            ddlView.bottomAnchor.constraint(equalTo: ddlPage.bottomAnchor),
            ddlView.leadingAnchor.constraint(equalTo: ddlPage.leadingAnchor),
            ddlView.trailingAnchor.constraint(equalTo: ddlPage.trailingAnchor),
            copyButton.topAnchor.constraint(equalTo: ddlPage.topAnchor, constant: 10),
            copyButton.trailingAnchor.constraint(equalTo: ddlPage.trailingAnchor, constant: -16),
        ])
    }

    private func buildStates() {
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .regular
        loadingSpinner.isDisplayedWhenStopped = false
        let loadingLabel = NSTextField(labelWithString: "Loading structure…")
        loadingLabel.font = .systemFont(ofSize: 12)
        loadingLabel.textColor = .secondaryLabelColor
        loadingBox.orientation = .vertical
        loadingBox.alignment = .centerX
        loadingBox.spacing = 8
        loadingBox.addArrangedSubview(loadingSpinner)
        loadingBox.addArrangedSubview(loadingLabel)
        loadingBox.translatesAutoresizingMaskIntoConstraints = false
        loadingBox.isHidden = true

        let icon = NSImageView(image: ShellTheme.symbol("exclamationmark.triangle", size: 24, description: "Error") ?? NSImage())
        icon.contentTintColor = .systemOrange
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.textColor = .secondaryLabelColor
        errorLabel.alignment = .center
        errorLabel.preferredMaxLayoutWidth = 420
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retry)
        errorBox.orientation = .vertical
        errorBox.alignment = .centerX
        errorBox.spacing = 10
        errorBox.addArrangedSubview(icon)
        errorBox.addArrangedSubview(errorLabel)
        errorBox.addArrangedSubview(retryButton)
        errorBox.translatesAutoresizingMaskIntoConstraints = false
        errorBox.isHidden = true
    }

    // MARK: Load

    private func load() {
        loadTask?.cancel()
        spinnerTask?.cancel()
        errorBox.isHidden = true
        let hasContent = structure != nil
        // A spinner only if the read takes longer than 150 ms.
        spinnerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            if hasContent {
                self.cornerSpinner.isHidden = false
                self.cornerSpinner.startAnimation(nil)
            } else {
                self.loadingBox.isHidden = false
                self.loadingSpinner.startAnimation(nil)
            }
        }
        let session = context.session
        let table = self.table
        loadTask = Task { [weak self] in
            do {
                let s = try await session.schema.structure(database: table.database, table: table.name)
                guard !Task.isCancelled else { return }
                self?.loaded(s)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(error)
            }
        }
    }

    private func stopSpinners() {
        spinnerTask?.cancel()
        loadingBox.isHidden = true
        loadingSpinner.stopAnimation(nil)
        cornerSpinner.stopAnimation(nil)
        cornerSpinner.isHidden = true
    }

    private func failed(_ error: Error) {
        stopSpinners()
        content.isHidden = true
        errorLabel.stringValue = error.dataArmMessage
        errorBox.isHidden = false
        context.setStatusMessage(nil)
    }

    private func loaded(_ s: TableStructure) {
        stopSpinners()
        errorBox.isHidden = true
        structure = s
        content.isHidden = false
        updateDetail(from: s.table)
        fillColumns(s)
        fillIndexes(s)
        fillKeys(s)
        ddlView.text = s.createStatement
        let counts = [plural(s.columns.count, "column"), plural(s.indexes.count, "index", "indexes"),
                      plural(s.foreignKeys.count, "foreign key")]
        context.setStatusMessage(counts.joined(separator: " · "))
    }

    private func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n) " + (n == 1 ? one : (many ?? one + "s"))
    }

    private func updateDetail(from t: TableSummary) {
        var parts = [t.kind == .view ? "View" : "Table"]
        if let engine = t.engine, !engine.isEmpty { parts.append(engine) }
        if let rows = ShellTheme.estimatedRows(t.estimatedRows) { parts.append("\(rows) rows") }
        if let bytes = t.dataBytes, t.kind == .table {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        parts.append(t.database)
        detailLabel.stringValue = parts.joined(separator: " · ")
        commentLabel.stringValue = t.comment
        commentLabel.isHidden = t.comment.isEmpty
    }

    // MARK: Lists

    private func fillColumns(_ s: TableStructure) {
        let columns = s.columns
        columnsList.setRows(count: columns.count, cell: { row, col in
            let c = columns[row]
            switch col.id {
            case "pos": return .dim("\(c.position)")
            case "name":
                var cell = StructureCell.plain(c.name)
                if c.isPrimaryKey {
                    cell.icon = ShellTheme.symbol("key.fill", size: 10, description: "Primary key")
                    cell.iconTint = .systemOrange
                    cell.toolTip = "Primary key"
                }
                return cell
            case "type": return .mono(c.columnType)
            case "null": return c.isNullable ? .dim("YES") : .plain("NO")
            case "default":
                if let d = c.defaultValue { return d.isEmpty ? StructureCell(text: "''", style: .monoDim) : .mono(d) }
                return c.isNullable ? StructureCell(text: "NULL", style: .nullMark) : .plain("")
            case "extra": return .dim(c.extra)
            case "collation": return StructureCell(text: c.collation ?? c.charset ?? "", style: .monoDim)
            default: return StructureCell(text: c.comment, style: .dim, toolTip: c.comment.isEmpty ? nil : c.comment)
            }
        }, copyText: { columns[$0].name })
    }

    private func fillIndexes(_ s: TableStructure) {
        let indexes = s.indexes
        indexesList.setRows(count: indexes.count, cell: { row, col in
            let ix = indexes[row]
            switch col.id {
            case "name":
                var cell = StructureCell.plain(ix.name)
                if ix.isPrimary {
                    cell.icon = ShellTheme.symbol("key.fill", size: 10, description: "Primary key")
                    cell.iconTint = .systemOrange
                }
                return cell
            case "columns": return .mono(ix.columns.joined(separator: ", "))
            case "unique": return ix.isUnique ? .plain("YES") : .dim("NO")
            default: return .dim(ix.type)
            }
        }, copyText: { indexes[$0].name })
    }

    private func fillKeys(_ s: TableStructure) {
        let keys = s.foreignKeys
        let here = table.database
        keysList.setRows(count: keys.count, cell: { row, col in
            let fk = keys[row]
            switch col.id {
            case "name": return .plain(fk.name)
            case "ref":
                let target = fk.referencedDatabase == here || fk.referencedDatabase.isEmpty
                    ? fk.referencedTable : "\(fk.referencedDatabase).\(fk.referencedTable)"
                let text = "\(fk.columns.joined(separator: ", ")) → \(target)(\(fk.referencedColumns.joined(separator: ", ")))"
                return StructureCell(text: text, style: .mono, toolTip: "Double-click to open \(target)")
            case "update": return .dim(fk.onUpdate)
            default: return .dim(fk.onDelete)
            }
        }, copyText: { keys[$0].name }, onOpen: { [weak self] row in
            guard let self else { return }
            let fk = keys[row]
            let db = fk.referencedDatabase.isEmpty ? self.table.database : fk.referencedDatabase
            self.context.openTable(TableSummary(database: db, name: fk.referencedTable, kind: .table))
        })
    }

    // MARK: Actions

    private func showPage(_ index: Int) {
        columnsList.isHidden = index != 0
        indexesList.isHidden = index != 1
        keysList.isHidden = index != 2
        ddlPage.isHidden = index != 3
    }

    @objc private func segmentChanged() {
        showPage(segments.selectedSegment)
        switch segments.selectedSegment {
        case 0: columnsList.focus()
        case 1: indexesList.focus()
        case 2: keysList.focus()
        default: ddlView.focus()
        }
    }

    @objc private func openData() { context.openTable(structure?.table ?? table) }

    @objc private func exportTapped() { export() }

    private func export() {
        guard let window = root.window else { return }
        ExportSheet.present(on: window, source: .table(structure?.table ?? table), context: context)
    }

    @objc private func retry() { load() }

    @objc private func copyDDL() {
        guard let ddl = structure?.createStatement else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ddl, forType: .string)
        copyButton.title = "Copied"
        copyButton.image = ShellTheme.symbol("checkmark", size: 11, description: nil)
        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled, let self else { return }
            self.copyButton.title = "Copy"
            self.copyButton.image = ShellTheme.symbol("doc.on.doc", size: 11, description: nil)
        }
    }

    // MARK: Test hooks

    func debugSelectSegment(_ index: Int) {
        guard (0..<4).contains(index) else { return }
        segments.selectedSegment = index
        showPage(index)
    }

    func debugSelectFirstRow() {
        columnsList.selectRow(0)
        indexesList.selectRow(0)
    }
}

/// Receives the menu commands (⌘R, ⇧⌘E) through the responder chain and hands them to the tab.
@MainActor
final class StructureRootView: NSView {
    var onRefresh: (() -> Void)?
    var onExport: (() -> Void)?

    @objc func refresh(_ sender: Any?) { onRefresh?() }
    @objc func exportResults(_ sender: Any?) { onExport?() }
}

/// What the workspace gets for `makeStructureTab`.
@MainActor
enum StructureTabs {
    static func make(table: TableSummary, context: WorkspaceContext) -> WorkspaceTabContent {
        let tab = StructureTab(table: table, context: context)
        UIDebugFlags.structureTabs.append(tab)
        return tab
    }
}
