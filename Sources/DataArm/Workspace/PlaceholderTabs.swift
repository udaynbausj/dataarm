import AppKit
import DataArmCore

/// Stand-ins until the real table, query and structure tabs exist. They are deliberately plain.
@MainActor
final class PlaceholderTabFactory: WorkspaceTabFactory {
    private var queryCounter = 0

    func makeTableTab(table: TableSummary, context: WorkspaceContext) -> WorkspaceTabContent {
        TableTab(table: table, context: context)
    }

    func makeQueryTab(initialSQL: String?, context: WorkspaceContext) -> WorkspaceTabContent {
        QueryTabs.make(initialSQL: initialSQL, context: context)
    }

    func makeStructureTab(table: TableSummary, context: WorkspaceContext) -> WorkspaceTabContent {
        StructureTabs.make(table: table, context: context)
    }
}

@MainActor
private final class PlaceholderQueryTab: NSObject, WorkspaceTabContent {
    let tabTitle: String
    var tabIcon: NSImage? { ShellTheme.symbol("terminal", size: 12, description: "Query") }
    let view: NSView
    var hasUnsavedChanges: Bool { false }

    init(title: String, sql: String) {
        tabTitle = title
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.font = Theme.Fonts.editor
        text.string = sql
        text.textContainerInset = NSSize(width: 12, height: 10)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.drawsBackground = true
        text.backgroundColor = .textBackgroundColor
        view = scroll
        super.init()
    }

    func tabWillClose() async -> Bool { true }
}

/// Table name, size line and the column list from `structure(...)`.
@MainActor
private final class PlaceholderColumnsTab: NSObject, WorkspaceTabContent, NSTableViewDataSource, NSTableViewDelegate {
    let tabTitle: String
    let view: NSView
    var hasUnsavedChanges: Bool { false }
    var tabIcon: NSImage? {
        ShellTheme.symbol(table.kind == .view ? "eye" : "tablecells", size: 12, description: table.kind.rawValue)
    }

    private let table: TableSummary
    private let tableView = NSTableView()
    private let headline = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "Loading…")
    private var columns: [ColumnDefinition] = []
    private var loadTask: Task<Void, Never>?

    init(table: TableSummary, context: WorkspaceContext, title: String, showCreate: Bool) {
        self.table = table
        self.tabTitle = title
        let root = NSView()
        view = root
        super.init()

        headline.stringValue = table.name
        headline.font = .systemFont(ofSize: 20, weight: .semibold)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail

        let header = NSStackView(views: [headline, detail])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 2
        header.translatesAutoresizingMaskIntoConstraints = false

        for (id, name, width) in [("name", "Column", 180.0), ("type", "Type", 160.0), ("key", "Key", 50.0),
                                  ("null", "Null", 50.0), ("default", "Default", 120.0), ("extra", "Extra", 160.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = name
            c.width = width
            c.minWidth = 40
            tableView.addTableColumn(c)
        }
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 22
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(header)
        root.addSubview(scroll)
        var constraints = [
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: ShellTheme.Spacing.l),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: ShellTheme.Spacing.l),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -ShellTheme.Spacing.l),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: ShellTheme.Spacing.m),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ]
        if showCreate {
            let cs = NSTextView.scrollableTextView()
            let tv = cs.documentView as! NSTextView
            tv.isEditable = false
            tv.font = Theme.Fonts.cell
            tv.textContainerInset = NSSize(width: 12, height: 8)
            tv.backgroundColor = .textBackgroundColor
            cs.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(cs)
            constraints += [
                cs.topAnchor.constraint(equalTo: scroll.bottomAnchor),
                cs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                cs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                cs.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                cs.heightAnchor.constraint(equalTo: root.heightAnchor, multiplier: 0.35),
            ]
            self.createTextView = tv
        } else {
            constraints.append(scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        loadTask = Task { [weak self] in
            do {
                let s = try await context.session.schema.structure(database: table.database, table: table.name)
                self?.show(s)
            } catch {
                self?.detail.stringValue = error.dataArmMessage
                self?.detail.textColor = .systemRed
            }
        }
    }

    private var createTextView: NSTextView?

    private func show(_ s: TableStructure) {
        columns = s.columns
        var parts = ["\(table.database)", table.kind == .view ? "view" : "table"]
        if let rows = ShellTheme.estimatedRows(table.estimatedRows) { parts.append("\(rows) rows") }
        parts.append("\(s.columns.count) columns")
        detail.stringValue = parts.joined(separator: " · ")
        createTextView?.string = s.createStatement
        tableView.reloadData()
    }

    func tabWillClose() async -> Bool {
        loadTask?.cancel()
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { columns.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue else { return nil }
        let c = columns[row]
        let text: String
        switch id {
        case "name": text = c.name
        case "type": text = c.columnType
        case "key": text = c.isPrimaryKey ? "PRI" : ""
        case "null": text = c.isNullable ? "YES" : "NO"
        case "default": text = c.defaultValue ?? (c.isNullable ? "NULL" : "")
        default: text = c.extra
        }
        let field = NSTextField(labelWithString: text)
        field.font = id == "type" || id == "name" ? Theme.Fonts.cell : .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        field.textColor = id == "default" && c.defaultValue == nil ? .tertiaryLabelColor : .labelColor
        let cell = NSTableCellView()
        cell.addSubview(field)
        field.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
