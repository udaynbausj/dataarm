import AppKit
import DataArmCore

/// What the tree asks the main window to do. Everything carries the connection it is about.
@MainActor
protocol SidebarDelegate: AnyObject {
    func sidebar(_ sidebar: SidebarViewController, open table: TableSummary, connection: UUID, inNewTab: Bool)
    func sidebar(_ sidebar: SidebarViewController, showStructureOf table: TableSummary, connection: UUID)
    func sidebar(_ sidebar: SidebarViewController, openQuery sql: String, connection: UUID)
    /// Reload the database list and loaded databases of `connection` (nil: every connected one).
    func sidebar(_ sidebar: SidebarViewController, reload connection: UUID?)
    /// The selection moved into `database` of `connection`; new consoles start there.
    func sidebar(_ sidebar: SidebarViewController, didSelectDatabase database: String, connection: UUID)
    func sidebar(_ sidebar: SidebarViewController, newConsoleIn database: String?, sql: String?, connection: UUID)
    /// Expanding, double-clicking or Return on a disconnected (or failed) connection.
    func sidebar(_ sidebar: SidebarViewController, connect profile: ConnectionProfile)
    func sidebar(_ sidebar: SidebarViewController, perform action: SidebarConnectionAction, on profile: ConnectionProfile)
    func sidebarSelectionDidChange(_ sidebar: SidebarViewController)
    /// "Jump to Console": show the consoles of `connection` in the right island.
    func sidebarJumpToConsoles(_ sidebar: SidebarViewController, connection: UUID?)
    /// Fills the context menu (and the menu bar's Database menu) for `node`.
    func sidebar(_ sidebar: SidebarViewController, fill menu: NSMenu, for node: TreeNode, forMenuBar: Bool)
    /// The menu for several selected rows; nil when they have no shared actions.
    func sidebar(_ sidebar: SidebarViewController, menuItemsForSelection nodes: [TreeNode]) -> [NSMenuItem]?
    /// An inline rename in the tree finished.
    func sidebar(_ sidebar: SidebarViewController, rename node: TreeNode, to name: String)
    /// F1 or Space: the documentation popover for `node`, shown next to `rect` in `view`.
    func sidebar(_ sidebar: SidebarViewController, showDocumentationFor node: TreeNode, at rect: NSRect, in view: NSView)
}

/// What a tree row is, for its menu and its documentation.
enum TreeNode {
    case folder(String)
    case connection(ConnectionProfile)
    case database(UUID, String)
    case section(UUID, String, SidebarSection.Kind)
    case table(UUID, TableSummary)
    case routine(UUID, RoutineSummary)
    case column(UUID, TableSummary, ColumnDefinition)

    var connection: UUID? {
        switch self {
        case .folder: return nil
        case .connection(let p): return p.id
        case .database(let c, _), .section(let c, _, _), .table(let c, _), .routine(let c, _), .column(let c, _, _): return c
        }
    }

    /// The database the node is in (none for folders and connections).
    var database: String? {
        switch self {
        case .database(_, let d), .section(_, let d, _): return d
        case .table(_, let t), .column(_, let t, _): return t.database
        case .routine(_, let r): return r.database
        default: return nil
        }
    }
}

enum SidebarConnectionAction {
    case disconnect, reconnect, refresh, edit, duplicate, delete, processList, metrics, newConsole
}

/// A place in the tree, for the breadcrumb: `Database › shop › dataarm_shop › tables › orders`.
enum TreePath: Equatable {
    case root
    case connection(UUID)
    case database(UUID, String)
    case folder(UUID, String, SidebarSection.Kind)
    case object(UUID, String, String)
}

// MARK: - Tree items

/// A folder of saved connections (`ConnectionProfile.group`).
final class SidebarFolder {
    let name: String
    var connections: [SidebarConnection] = []
    var shown: [SidebarConnection] = []
    init(name: String) { self.name = name }
}

/// One saved connection. Its children are its databases once it is connected.
final class SidebarConnection {
    var profile: ConnectionProfile
    var phase: ConnectionPhase = .disconnected
    var tree: DatabaseTree?
    /// The small spinner at the right of the row is showing (a refresh has run longer than 150 ms).
    var refreshShown = false
    var refreshShownAt: ContinuousClock.Instant?
    var refreshTask: Task<Void, Never>?
    /// "Connecting…" or the error, under the connection while it has no databases to show.
    let placeholder: SidebarPlaceholder
    init(profile: ConnectionProfile) {
        self.profile = profile
        placeholder = SidebarPlaceholder(connection: profile.id, database: nil)
    }
    var id: UUID { profile.id }
}

/// The databases of one connected connection, and what of them is open.
@MainActor
final class DatabaseTree {
    let connection: UUID
    let model: SchemaModel
    var nodes: [String: SidebarDatabase] = [:]
    var userNodes: [SidebarDatabase] = []
    let systemGroup: SidebarSystemGroup
    /// Top level under the connection as shown: user databases, then the system schemas if any.
    var top: [AnyObject] = []
    var expandedDatabases: Set<String> = []
    var collapsedSections: Set<String> = []
    /// Tables whose columns are shown (`SidebarEntry.id`).
    var expandedTables: Set<String> = []
    var systemExpanded = false
    var restoredExpansion = false

    init(connection: UUID, model: SchemaModel) {
        self.connection = connection
        self.model = model
        systemGroup = SidebarSystemGroup(connection: connection)
    }
}

/// One database in the tree. Its sections exist once its contents are loaded.
final class SidebarDatabase {
    let connection: UUID
    let name: String
    let isSystem: Bool
    var sections: [SidebarSection] = []
    /// Sections with something to show (all of them without a filter).
    var shown: [SidebarSection] = []
    var state: SchemaModel.LoadState = .idle
    let placeholder: SidebarPlaceholder
    init(connection: UUID, name: String, isSystem: Bool) {
        self.connection = connection
        self.name = name
        self.isSystem = isSystem
        placeholder = SidebarPlaceholder(connection: connection, database: name)
    }
}

/// The dim "system schemas" node at the bottom of a connection: information_schema, mysql, performance_schema, sys.
final class SidebarSystemGroup {
    let connection: UUID
    var databases: [SidebarDatabase] = []
    var shown: [SidebarDatabase] = []
    init(connection: UUID) { self.connection = connection }
}

/// "Loading…", "Connecting…" or an error, where there is nothing else to show yet.
final class SidebarPlaceholder {
    let connection: UUID
    let database: String?
    var text = "Loading…"
    var isError = false
    init(connection: UUID, database: String?) {
        self.connection = connection
        self.database = database
    }
}

/// `tables 5`, `views 1`, `routines 2` under a database.
final class SidebarSection {
    enum Kind: String, CaseIterable {
        case tables, views, routines

        var title: String { rawValue }
        /// The glyph of the objects inside.
        var symbol: String {
            switch self {
            case .tables: return "tablecells"
            case .views: return "eye"
            case .routines: return "function"
            }
        }
    }

    let connection: UUID
    let database: String
    let kind: Kind
    var all: [SidebarEntry] = []
    var shown: [SidebarEntry] = []
    init(connection: UUID, database: String, kind: Kind) {
        self.connection = connection
        self.database = database
        self.kind = kind
    }
    var key: String { "\(database)/\(kind.rawValue)" }
}

/// A table, view or routine. Tables and views open to their columns, read when first expanded.
final class SidebarEntry {
    enum Payload {
        case table(TableSummary)
        case routine(RoutineSummary)
    }
    let connection: UUID
    var payload: Payload
    let name: FuzzyText
    var positions: [Int] = []
    var rowsText: String?
    /// Columns, then `indexes` and `foreign keys`, once the structure is read.
    var children: [AnyObject] = []
    let placeholder: SidebarPlaceholder

    init(connection: UUID, table: TableSummary) {
        self.connection = connection
        payload = .table(table)
        name = FuzzyText(table.name)
        rowsText = table.kind == .table ? ShellTheme.estimatedRows(table.estimatedRows) : nil
        placeholder = SidebarPlaceholder(connection: connection, database: table.database)
    }
    init(connection: UUID, routine: RoutineSummary) {
        self.connection = connection
        payload = .routine(routine)
        name = FuzzyText(routine.name)
        rowsText = nil
        placeholder = SidebarPlaceholder(connection: connection, database: routine.database)
    }
    var id: String {
        switch payload {
        case .table(let t): return "\(connection.uuidString)/\(t.id)"
        case .routine(let r): return "\(connection.uuidString)/\(r.id)"
        }
    }
    var database: String {
        switch payload {
        case .table(let t): return t.database
        case .routine(let r): return r.database
        }
    }
    var table: TableSummary? {
        if case .table(let t) = payload { return t }
        return nil
    }
}

/// One column under a table: name, dim type, a key for the primary key.
final class SidebarColumn {
    let column: ColumnDefinition
    init(_ c: ColumnDefinition) { column = c }
}

/// `indexes 2` / `foreign keys 1` under a table.
final class SidebarDetailFolder {
    let title: String
    let symbol: String
    let items: [SidebarDetail]
    init(title: String, symbol: String, items: [SidebarDetail]) {
        self.title = title
        self.symbol = symbol
        self.items = items
    }
}

final class SidebarDetail {
    let name: String
    let detail: String
    let symbol: String
    init(name: String, detail: String, symbol: String) {
        self.name = name
        self.detail = detail
        self.symbol = symbol
    }
}

/// The tree. Its disclosure chevrons and cells sit where DataGrip's do (one level = 17 pt), and typing in it
/// opens the filter, like a speed search.
private final class SidebarOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    var onType: ((String) -> Void)?
    var onDocumentation: (() -> Void)?
    static let leftInset: CGFloat = 13
    static let chevronWidth: CGFloat = 16

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?(); return }
        // F1 or Space: Quick Documentation, as in DataGrip.
        if event.keyCode == 122 || (event.keyCode == 49 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty) {
            onDocumentation?()
            return
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, let chars = event.characters, let first = chars.unicodeScalars.first,
           CharacterSet.alphanumerics.union(.punctuationCharacters).union(CharacterSet(charactersIn: "_.")).contains(first) {
            onType?(chars)
            return
        }
        super.keyDown(with: event)
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var f = super.frameOfOutlineCell(atRow: row)
        guard f.width > 0 else { return f }
        f.origin.x = Self.leftInset + CGFloat(level(forRow: row)) * indentationPerLevel
        f.size.width = Self.chevronWidth
        return f
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let f = super.frameOfCell(atColumn: column, row: row)
        let x = Self.leftInset + CGFloat(level(forRow: row)) * indentationPerLevel + Self.chevronWidth + 2
        return NSRect(x: x, y: f.minY, width: max(0, bounds.width - x - 6), height: f.height)
    }
}

/// The selection as a rounded pill: blue while the tree has the keyboard, grey otherwise.
private final class SidebarRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let r = NSRect(x: 11, y: bounds.minY + 0.5, width: max(0, bounds.width - 23), height: bounds.height - 1)
        (isEmphasized ? Theme.Colors.selectionFill : ShellTheme.Colors.rowSelected).setFill()
        NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

// MARK: - Sidebar

/// The Database Explorer: every saved connection, in its folder. Expanding one connects it; its children are its
/// databases (database ▸ tables 7 ▸ orders ▸ columns), read when first expanded. The filter searches connection
/// names and every loaded database; `shop.ord` narrows to databases starting with `shop`.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSSearchFieldDelegate, NSMenuDelegate {
    weak var delegate: SidebarDelegate?

    private let filterField = NSSearchField()
    private let filterRow = NSView()
    private let outline = SidebarOutlineView()
    private let scroll = NSScrollView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let toolbar = ExplorerToolbar()

    private var connections: [UUID: SidebarConnection] = [:]
    private var order: [SidebarConnection] = []
    private var folders: [String: SidebarFolder] = [:]
    /// Top level as shown: folders, then connections without a folder.
    private var top: [AnyObject] = []
    private var applyingTree = false
    private(set) var filterText = ""
    private(set) var envFilter: ConnectionEnvironment?
    private var expandedConnections: Set<UUID> = []
    private var collapsedFolders: Set<String> = []
    private var showSystem = true
    private var showRowEstimates = true
    private var sortByName = false

    static let envKey = "DataArm.welcomeEnvironment"
    private static let expandedKey = "main.expandedConnections"

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        let prefs = AppServices.shared?.preferences
        if let raw = AppServices.shared?.options.envFilter ?? prefs?.string(Self.envKey) {
            envFilter = ConnectionEnvironment(rawValue: raw)
        }
        for s in prefs?.strings(Self.expandedKey) ?? [] {
            if let id = UUID(uuidString: s) { expandedConnections.insert(id) }
            if s.hasPrefix("folder-closed:") { collapsedFolders.insert(String(s.dropFirst(14))) }
        }
        showSystem = prefs?.string("explorer.showSystem") != "off"
        showRowEstimates = prefs?.string("explorer.rowEstimates") != "off"
        sortByName = prefs?.string("explorer.sort") == "name"
    }
    convenience init() { self.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        view = root

        let title = NSTextField(labelWithString: "Database Explorer")
        title.font = ShellTheme.Fonts.chromeSemibold
        title.textColor = ShellTheme.Colors.textPrimary
        let titleRow = NSView()
        title.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(title)

        toolbar.owner = self

        filterField.placeholderString = "Filter connections and tables"
        filterField.delegate = self
        filterField.sendsSearchStringImmediately = true
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: 12)
        filterField.setAccessibilityLabel("Filter connections and tables")
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterRow.addSubview(filterField)
        filterRow.isHidden = true

        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.headerView = nil
        outline.allowsMultipleSelection = true
        outline.style = .plain
        outline.selectionHighlightStyle = .regular
        outline.backgroundColor = .clear
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.rowSizeStyle = .custom
        outline.floatsGroupRows = false
        outline.indentationPerLevel = ShellTheme.Metrics.treeIndent
        outline.indentationMarkerFollowsCell = false
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openClicked)
        outline.onReturn = { [weak self] in self?.openSelected(inNewTab: false) }
        outline.onType = { [weak self] text in self?.beginSpeedSearch(text) }
        outline.onDocumentation = { [weak self] in self?.showDocumentation() }
        outline.autosaveExpandedItems = false
        outline.setAccessibilityLabel("Database Explorer")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 6, right: 0)

        messageLabel.alignment = .center
        messageLabel.textColor = ShellTheme.Colors.textSecondary
        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.isHidden = true

        let line1 = HairlineView()
        let line2 = HairlineView()
        for v in [titleRow, line1, toolbar, line2, filterRow, scroll, messageLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m = ShellTheme.Metrics.self
        filterTop = scroll.topAnchor.constraint(equalTo: line2.bottomAnchor)
        NSLayoutConstraint.activate([
            titleRow.topAnchor.constraint(equalTo: root.topAnchor),
            titleRow.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            titleRow.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            titleRow.heightAnchor.constraint(equalToConstant: m.explorerTitleHeight),
            title.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor, constant: 11),
            title.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: titleRow.trailingAnchor, constant: -8),
            line1.topAnchor.constraint(equalTo: titleRow.bottomAnchor),
            line1.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line1.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line1.heightAnchor.constraint(equalToConstant: 1),
            toolbar.topAnchor.constraint(equalTo: line1.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            toolbar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -6),
            toolbar.heightAnchor.constraint(equalToConstant: m.explorerToolbarHeight - 1),
            line2.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            line2.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line2.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line2.heightAnchor.constraint(equalToConstant: 1),
            filterRow.topAnchor.constraint(equalTo: line2.bottomAnchor),
            filterRow.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            filterRow.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            filterRow.heightAnchor.constraint(equalToConstant: 32),
            filterField.leadingAnchor.constraint(equalTo: filterRow.leadingAnchor, constant: 8),
            filterField.trailingAnchor.constraint(equalTo: filterRow.trailingAnchor, constant: -8),
            filterField.centerYAnchor.constraint(equalTo: filterRow.centerYAnchor),
            filterTop,
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            messageLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -20),
            messageLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])
        reloadAll()
        NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didResignKeyNotification, object: nil)
    }

    private var filterTop: NSLayoutConstraint!

    @objc private func windowFocusChanged() { toolbar.validate() }

    // MARK: Filter field (shown on ⇧⌘F or when typing in the tree)

    private func setFilterVisible(_ visible: Bool) {
        guard filterRow.isHidden == visible else { return }
        filterRow.isHidden = !visible
        filterTop.isActive = false
        filterTop = scroll.topAnchor.constraint(equalTo: visible ? filterRow.bottomAnchor : filterRow.topAnchor)
        filterTop.isActive = true
    }

    var isFilterVisible: Bool { !filterRow.isHidden }

    func focusFilter() {
        setFilterVisible(true)
        view.window?.makeFirstResponder(filterField)
    }
    func focusList() { view.window?.makeFirstResponder(outline) }

    private func beginSpeedSearch(_ text: String) {
        setFilterVisible(true)
        view.window?.makeFirstResponder(filterField)
        setFilter(filterField.stringValue + text)
        filterField.currentEditor()?.selectedRange = NSRange(location: (filterField.stringValue as NSString).length, length: 0)
    }

    var isFirstResponderInside: Bool {
        guard let r = view.window?.firstResponder as? NSView else { return false }
        return r.isDescendant(of: view)
    }

    /// Titles of the "+" menu above the tree, for tests.
    var addMenuTitles: [String] { toolbar.makeAddMenu().items.map { $0.isSeparatorItem ? "—" : $0.title } }

    @objc fileprivate func importDataGrip() { beginImport { _ in .dataGrip } }
    @objc fileprivate func importWorkbench() { beginImport { $0.workbenchSource } }

    private func beginImport(_ source: (AppServices) -> ImportSource) {
        guard let services = AppServices.shared else { return }
        let welcome = services.makeWelcome()
        welcome.present()
        welcome.beginImport(source(services))
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        fitColumn()
    }

    func outlineViewColumnDidResize(_ notification: Notification) { fitColumn() }

    /// The one column is exactly as wide as the list, so the badges at the row end never run past the edge.
    private func fitColumn() {
        let w = scroll.contentSize.width
        guard w > 0, let column = outline.tableColumns.first, abs(column.width - w) > 0.5 else { return }
        column.width = w
    }

    // MARK: Connections

    /// The saved connections changed (loaded, added, edited, deleted). Live state is kept.
    func setProfiles(_ profiles: [ConnectionProfile]) {
        var fresh: [UUID: SidebarConnection] = [:]
        order = profiles.map { p in
            let c = connections[p.id] ?? SidebarConnection(profile: p)
            // A connected one keeps the profile it was opened with (read-only may be forced on).
            if c.tree == nil { c.profile = p }
            fresh[p.id] = c
            return c
        }
        connections = fresh
        if let f = envFilter, !profiles.contains(where: { $0.environment == f }) { envFilter = nil }
        reloadAll()
    }

    /// Saved connections in tree order (the explorer's sort applies).
    var profiles: [ConnectionProfile] { sorted(order).map(\.profile) }

    private func sorted(_ list: [SidebarConnection]) -> [SidebarConnection] {
        sortByName ? list.sorted { $0.profile.name.localizedCaseInsensitiveCompare($1.profile.name) == .orderedAscending } : list
    }

    func connection(_ id: UUID) -> SidebarConnection? { connections[id] }

    /// Shows only connections of `env` (nil: all). Shared with the welcome window.
    func setEnvironmentFilter(_ env: ConnectionEnvironment?) {
        envFilter = env
        AppServices.shared?.preferences.set(env?.rawValue ?? "all", for: Self.envKey)
        reloadAll()
        delegate?.sidebarSelectionDidChange(self)
    }

    /// A connection connected (with its schema model) or went away.
    func setPhase(_ phase: ConnectionPhase, for id: UUID, live: LiveConnection? = nil) {
        guard let c = connections[id] else { return }
        let wasConnected = c.tree != nil
        c.phase = phase
        if let live {
            c.profile = live.profile
            if c.tree == nil {
                let tree = DatabaseTree(connection: id, model: live.schema)
                restoreExpansion(tree)
                c.tree = tree
                NotificationCenter.default.addObserver(self, selector: #selector(modelChanged(_:)),
                                                       name: .schemaModelDidChange, object: live.schema)
                NotificationCenter.default.addObserver(self, selector: #selector(refreshingChanged(_:)),
                                                       name: .schemaModelRefreshingDidChange, object: live.schema)
            }
        }
        switch phase {
        case .disconnected:
            if let t = c.tree {
                NotificationCenter.default.removeObserver(self, name: .schemaModelDidChange, object: t.model)
                NotificationCenter.default.removeObserver(self, name: .schemaModelRefreshingDidChange, object: t.model)
            }
            c.refreshTask?.cancel()
            c.refreshTask = nil
            c.refreshShown = false
            c.tree = nil
        case .connecting, .reconnecting:
            c.placeholder.text = "Connecting…"
            c.placeholder.isError = false
        case .failed(let m), .lost(let m):
            c.placeholder.text = m
            c.placeholder.isError = true
        case .connected:
            break
        }
        if let t = c.tree { rebuild(t) }
        applyingTree = true
        if isShown(c) {
            outline.reloadItem(c, reloadChildren: true)
            switch phase {
            case .connecting, .connected, .failed:
                if phase == .connected || phase == .connecting || !wasConnected { outline.expandItem(c) }
                if let t = c.tree { expandTree(t) }
            case .disconnected:
                outline.collapseItem(c)
            default: break
            }
        } else {
            reloadAll()
        }
        applyingTree = false
        reloadRow(of: c)
        if phase == .connected { expandedConnections.insert(id); saveExpansion() }
        toolbar.validate()
    }

    private func isShown(_ c: SidebarConnection) -> Bool { outline.row(forItem: c) >= 0 }

    /// Selects the connection's row (and opens it unless `expand` is false).
    func reveal(connection id: UUID, expand: Bool = true) {
        guard let c = connections[id] else { return }
        if let key = folderName(c.profile), let folder = folders[key] { outline.expandItem(folder) }
        let row = outline.row(forItem: c)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    private func reloadRow(of item: AnyObject) {
        let row = outline.row(forItem: item)
        if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
    }

    // MARK: Model to tree

    /// Shows the refresh spinner only after 150 ms and keeps it at least 300 ms, so quick refreshes never flicker.
    @objc private func refreshingChanged(_ note: Notification) {
        guard let model = note.object as? SchemaModel, let c = order.first(where: { $0.tree?.model === model }) else { return }
        if model.isRefreshing {
            if c.refreshShown { c.refreshTask?.cancel(); c.refreshTask = nil; return }
            guard c.refreshTask == nil else { return }
            c.refreshTask = Task { @MainActor [weak self, weak c, weak model] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, let c, !Task.isCancelled, model?.isRefreshing == true else { return }
                c.refreshTask = nil
                c.refreshShown = true
                c.refreshShownAt = .now
                self.reloadRow(of: c)
            }
        } else {
            c.refreshTask?.cancel()
            c.refreshTask = nil
            guard c.refreshShown else { return }
            let left = Duration.milliseconds(300) - (c.refreshShownAt.map { ContinuousClock.now - $0 } ?? .zero)
            c.refreshTask = Task { @MainActor [weak self, weak c] in
                if left > .zero { try? await Task.sleep(for: left) }
                guard let self, let c, !Task.isCancelled else { return }
                c.refreshTask = nil
                c.refreshShown = false
                self.reloadRow(of: c)
            }
        }
    }

    /// Screenshots only: shows the refresh spinner on every connection row and keeps it there.
    func debugShowRefreshSpinner() {
        for c in order { c.refreshShown = true; c.refreshShownAt = .now; reloadRow(of: c) }
    }

    /// For the self-test: is the spinner showing on this connection's row?
    func isRefreshSpinnerShown(connection id: UUID) -> Bool { connections[id]?.refreshShown ?? false }

    @objc private func modelChanged(_ note: Notification) {
        guard let model = note.object as? SchemaModel,
              let c = order.first(where: { $0.tree?.model === model }), let tree = c.tree else { return }
        if let tableID = note.userInfo?["table"] as? String {
            structureChanged(tableID, in: tree)
        } else if let db = note.userInfo?["database"] as? String {
            databaseChanged(db, in: tree)
            reloadRow(of: c)
        } else if note.userInfo?["currentOnly"] != nil {
            for row in 0..<outline.numberOfRows where (outline.item(atRow: row) as? SidebarDatabase)?.connection == c.id {
                outline.reloadData(forRowIndexes: [row], columnIndexes: [0])
            }
        } else {
            rebuild(tree)
            applyingTree = true
            if isShown(c) {
                let selected = selectionKey()
                outline.reloadItem(c, reloadChildren: true)
                if outline.isItemExpanded(c) { expandTree(tree) }
                if let selected { select(key: selected) }
            }
            applyingTree = false
            if !tree.model.userDatabases.isEmpty {
                AppServices.shared?.preferences.set("\(tree.model.userDatabases.count)", for: "explorer.count.\(c.id.uuidString)")
            }
            reloadRow(of: c)
        }
    }

    /// The database list (or the whole model) changed. Nodes are kept by name, so expansion survives.
    private func rebuild(_ tree: DatabaseTree) {
        var fresh: [String: SidebarDatabase] = [:]
        tree.userNodes = []
        tree.systemGroup.databases = []
        for name in tree.model.databases {
            let node = tree.nodes[name] ?? SidebarDatabase(connection: tree.connection, name: name,
                                                           isSystem: SchemaModel.systemDatabases.contains(name))
            fresh[name] = node
            fill(node, model: tree.model)
            if node.isSystem { tree.systemGroup.databases.append(node) } else { tree.userNodes.append(node) }
        }
        tree.nodes = fresh
        if !tree.restoredExpansion, let db = tree.model.currentDatabase, fresh[db] != nil {
            tree.expandedDatabases.insert(db)
            tree.restoredExpansion = true
        }
        for db in tree.expandedDatabases where fresh[db] != nil { tree.model.load(db) }
        applyFilter(tree)
    }

    private func databaseChanged(_ name: String, in tree: DatabaseTree) {
        guard let node = tree.nodes[name] else { return }
        let selected = selectionKey()
        fill(node, model: tree.model)
        if !filterText.isEmpty {
            reloadAll()
            return
        }
        node.shown = node.sections
        applyingTree = true
        if outline.row(forItem: node) >= 0 {
            outline.reloadItem(node, reloadChildren: true)
            if outline.isItemExpanded(node) || tree.expandedDatabases.contains(name) { expandChildren(of: node, tree: tree) }
        }
        if let selected, selectionKey() != selected { select(key: selected) }
        applyingTree = false
    }

    /// A table's columns arrived: fill its node and show them.
    private func structureChanged(_ tableID: String, in tree: DatabaseTree) {
        let entryID = "\(tree.connection.uuidString)/\(tableID)"
        guard let entry = findEntry(entryID, in: tree) else { return }
        fillColumns(entry, model: tree.model)
        applyingTree = true
        if outline.row(forItem: entry) >= 0 {
            let selected = selectionKey()
            outline.reloadItem(entry, reloadChildren: true)
            if tree.expandedTables.contains(entry.id) { outline.expandItem(entry) }
            if let selected { select(key: selected) }
        }
        applyingTree = false
    }

    private func findEntry(_ id: String, in tree: DatabaseTree) -> SidebarEntry? {
        for node in tree.nodes.values { for s in node.sections { if let e = s.all.first(where: { $0.id == id }) { return e } } }
        return nil
    }

    private func fill(_ node: SidebarDatabase, model: SchemaModel) {
        guard let c = model.contents(of: node.name) else {
            node.state = .idle
            node.placeholder.text = "Loading…"
            return
        }
        node.state = c.state
        if case .failed(let m) = c.state, c.tables.isEmpty, c.routines.isEmpty {
            node.placeholder.text = m
            node.placeholder.isError = true
            node.sections = []
            return
        }
        node.placeholder.isError = false
        if c.state == .loading && c.tables.isEmpty && c.routines.isEmpty && node.sections.isEmpty {
            node.placeholder.text = "Loading…"
            return
        }
        if c.state != .loaded && !node.sections.isEmpty { return }
        var sections: [SidebarSection] = []
        for kind in SidebarSection.Kind.allCases {
            let s = node.sections.first(where: { $0.kind == kind })
                ?? SidebarSection(connection: node.connection, database: node.name, kind: kind)
            let conn = node.connection
            // Entries are kept by id so an expanded table stays expanded through a refresh.
            let old = Dictionary(s.all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            func entry(_ t: TableSummary) -> SidebarEntry {
                let e = SidebarEntry(connection: conn, table: t)
                if let o = old[e.id] { o.payload = .table(t); o.rowsText = e.rowsText; return o }
                return e
            }
            func entry(_ r: RoutineSummary) -> SidebarEntry {
                let e = SidebarEntry(connection: conn, routine: r)
                return old[e.id] ?? e
            }
            switch kind {
            case .tables: s.all = c.tables.filter { $0.kind == .table }.map(entry)
            case .views: s.all = c.tables.filter { $0.kind == .view }.map(entry)
            case .routines: s.all = c.routines.map(entry)
            }
            for e in s.all { fillColumns(e, model: model) }
            s.shown = s.all
            if !s.all.isEmpty { sections.append(s) }
        }
        node.sections = sections
        node.shown = sections
        node.placeholder.text = sections.isEmpty ? "Empty" : "Loading…"
    }

    /// Columns, indexes and foreign keys of a table, once read.
    private func fillColumns(_ e: SidebarEntry, model: SchemaModel) {
        guard let t = e.table else { return }
        if let s = model.structure(of: t) {
            var kids: [AnyObject] = s.columns.sorted { $0.position < $1.position }.map(SidebarColumn.init)
            let indexes = s.indexes.filter { !$0.isPrimary }
            if !indexes.isEmpty {
                kids.append(SidebarDetailFolder(title: "indexes", symbol: "list.number", items: indexes.map {
                    SidebarDetail(name: $0.name, detail: ($0.isUnique ? "unique " : "") + "(" + $0.columns.joined(separator: ", ") + ")",
                                  symbol: "list.number")
                }))
            }
            if !s.foreignKeys.isEmpty {
                kids.append(SidebarDetailFolder(title: "foreign keys", symbol: "link", items: s.foreignKeys.map {
                    SidebarDetail(name: $0.name, detail: "→ \($0.referencedTable)(\($0.referencedColumns.joined(separator: ", ")))",
                                  symbol: "link")
                }))
            }
            e.children = kids
        } else if let err = model.structureErrors[t.id] {
            e.children = []
            e.placeholder.text = err
            e.placeholder.isError = true
        } else {
            e.children = []
            e.placeholder.text = "Loading…"
            e.placeholder.isError = false
        }
    }

    /// Applies the filter to one connection's databases.
    private func applyFilter(_ tree: DatabaseTree) {
        let pattern = Fuzzy.pattern(tablePart)
        let dbPattern = databasePart
        var shownUser: [SidebarDatabase] = []
        var shownSystem: [SidebarDatabase] = []
        for node in tree.userNodes + tree.systemGroup.databases {
            if filterText.isEmpty {
                for s in node.sections { s.shown = s.all; for e in s.all { e.positions = [] } }
                node.shown = node.sections
            } else {
                if let dbPattern, node.name.range(of: dbPattern, options: [.caseInsensitive, .anchored]) == nil {
                    node.shown = []
                } else {
                    for s in node.sections {
                        if pattern.isEmpty {
                            s.shown = s.all
                        } else {
                            var hits: [(SidebarEntry, FuzzyMatch)] = []
                            for e in s.all { if let m = Fuzzy.match(pattern, in: e.name) { hits.append((e, m)) } }
                            hits.sort { $0.1.score > $1.1.score }
                            for (e, m) in hits { e.positions = m.positions }
                            s.shown = hits.map(\.0)
                        }
                    }
                    node.shown = node.sections.filter { !$0.shown.isEmpty }
                }
                if node.shown.isEmpty {
                    let nameHit = dbPattern == nil && !filterText.contains(".")
                        && node.name.range(of: filterText, options: .caseInsensitive) != nil
                    if !nameHit { continue }
                }
            }
            if node.isSystem { shownSystem.append(node) } else { shownUser.append(node) }
        }
        tree.systemGroup.shown = shownSystem
        tree.top = shownUser
        if !shownSystem.isEmpty, showSystem || !filterText.isEmpty { tree.top.append(tree.systemGroup) }
    }

    /// Rebuilds what is shown at every level and reloads the outline.
    private func reloadAll() {
        let selected = selectionKey()
        folders = [:]
        var shown: [SidebarConnection] = []
        for c in sorted(order) {
            if let t = c.tree { applyFilter(t) }
            if visible(c) { shown.append(c) }
        }
        top = children(of: shown)

        applyingTree = true
        outline.reloadData()
        let filtering = !filterText.isEmpty
        for f in folders.values where filtering || !collapsedFolders.contains(f.name) { outline.expandItem(f) }
        // Only connected ones open: a remembered expansion waits, collapsed, until the user connects.
        for c in order where visible(c) {
            if c.tree != nil, filtering || expandedConnections.contains(c.id) || c.phase != .connected {
                outline.expandItem(c)
                if let t = c.tree { expandTree(t) }
            } else if case .failed = c.phase {
                outline.expandItem(c)
            } else if c.phase == .connecting {
                outline.expandItem(c)
            }
        }
        applyingTree = false
        if let selected, select(key: selected) {
        } else if filtering, let first = firstEntryRow() {
            outline.selectRowIndexes([first], byExtendingSelection: false)
        }
        updateMessage()
        toolbar.validate()
    }

    /// The folder a connection is listed in, or nil when it is listed directly.
    private func folderName(_ p: ConnectionProfile) -> String? {
        guard let g = p.group, !g.isEmpty else { return nil }
        return g
    }

    /// Folders (sorted), then the connections that are in none, for one list of connections.
    private func children(of list: [SidebarConnection]) -> [AnyObject] {
        var loose: [SidebarConnection] = []
        var made: [SidebarFolder] = []
        for c in list {
            if let f = folderName(c.profile) {
                if folders[f] == nil { let n = SidebarFolder(name: f); folders[f] = n; made.append(n) }
                folders[f]!.shown.append(c)
            } else {
                loose.append(c)
            }
        }
        let sortedFolders = made.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return sortedFolders + loose
    }

    /// Shown under the environment filter and the text filter.
    private func visible(_ c: SidebarConnection) -> Bool {
        if let f = envFilter, c.profile.environment != f { return false }
        guard !filterText.isEmpty else { return true }
        if c.profile.name.range(of: filterText, options: .caseInsensitive) != nil { return true }
        guard let t = c.tree else { return false }
        return !t.top.isEmpty
    }

    private func expandTree(_ tree: DatabaseTree) {
        let filtering = !filterText.isEmpty
        if filtering {
            if !tree.systemGroup.shown.isEmpty { outline.expandItem(tree.systemGroup) }
            for case let node as SidebarDatabase in tree.top + tree.systemGroup.shown where !node.shown.isEmpty {
                outline.expandItem(node)
                for s in node.shown { outline.expandItem(s) }
            }
        } else {
            if tree.systemExpanded { outline.expandItem(tree.systemGroup) }
            for node in tree.userNodes + tree.systemGroup.databases where tree.expandedDatabases.contains(node.name) {
                outline.expandItem(node)
                expandChildren(of: node, tree: tree)
            }
        }
    }

    private func expandChildren(of node: SidebarDatabase, tree: DatabaseTree) {
        for s in node.shown where !tree.collapsedSections.contains(s.key) || !filterText.isEmpty {
            outline.expandItem(s)
            guard filterText.isEmpty else { continue }
            for e in s.shown where tree.expandedTables.contains(e.id) {
                if let t = e.table { tree.model.loadStructure(t) }
                outline.expandItem(e)
            }
        }
    }

    /// A stable key for the selected row, to find it again after a reload.
    private func selectionKey() -> String? {
        let row = outline.selectedRow
        guard row >= 0 else { return nil }
        return key(of: outline.item(atRow: row))
    }

    private func key(of item: Any?) -> String? {
        switch item {
        case let e as SidebarEntry: return "e:" + e.id
        case let d as SidebarDatabase: return "d:\(d.connection.uuidString)/\(d.name)"
        case let c as SidebarConnection: return "c:\(c.id.uuidString)"
        case let s as SidebarSection: return "s:\(s.connection.uuidString)/\(s.key)"
        default: return nil
        }
    }

    @discardableResult
    private func select(key k: String) -> Bool {
        for row in 0..<outline.numberOfRows where key(of: outline.item(atRow: row)) == k {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            return true
        }
        return false
    }

    private func firstEntryRow() -> Int? {
        (0..<outline.numberOfRows).first { outline.item(atRow: $0) is SidebarEntry }
    }

    private var databasePart: String? {
        guard let dot = filterText.firstIndex(of: ".") else { return nil }
        let p = filterText[..<dot].trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? nil : p
    }

    private var tablePart: String {
        guard let dot = filterText.firstIndex(of: ".") else { return filterText }
        return String(filterText[filterText.index(after: dot)...])
    }

    private func restoreExpansion(_ tree: DatabaseTree) {
        let saved = AppServices.shared?.preferences.strings("sidebar.expanded.\(tree.connection.uuidString)") ?? []
        for s in saved {
            if s.hasPrefix("db:") { tree.expandedDatabases.insert(String(s.dropFirst(3))) }
            if s.hasPrefix("closed:") { tree.collapsedSections.insert(String(s.dropFirst(7))) }
            if s.hasPrefix("table:") { tree.expandedTables.insert(String(s.dropFirst(6))) }
            if s == "system" { tree.systemExpanded = true }
        }
        tree.restoredExpansion = !saved.isEmpty
    }

    private func saveExpansion(_ tree: DatabaseTree) {
        var list = tree.expandedDatabases.sorted().map { "db:" + $0 }
        list += tree.collapsedSections.sorted().map { "closed:" + $0 }
        list += tree.expandedTables.sorted().map { "table:" + $0 }
        if tree.systemExpanded { list.append("system") }
        AppServices.shared?.preferences.set(list, for: "sidebar.expanded.\(tree.connection.uuidString)")
    }

    private func saveExpansion() {
        var list = expandedConnections.map(\.uuidString)
        list += collapsedFolders.map { "folder-closed:" + $0 }
        AppServices.shared?.preferences.set(list, for: Self.expandedKey)
    }

    private func updateMessage() {
        var text: String?
        if order.isEmpty {
            text = "No connections yet. Use + above to add one."
        } else if top.isEmpty {
            text = filterText.isEmpty ? "No connections in this environment." : "No matches for “\(filterText)”."
        }
        messageLabel.stringValue = text ?? ""
        messageLabel.isHidden = text == nil
    }

    // MARK: Filter

    func controlTextDidChange(_ obj: Notification) {
        setFilter(filterField.stringValue)
    }

    func setFilter(_ text: String) {
        if filterField.stringValue != text { filterField.stringValue = text }
        if !text.isEmpty { setFilterVisible(true) }
        filterText = text.trimmingCharacters(in: .whitespaces)
        if let db = databasePart {
            for c in order { if let t = c.tree {
                for name in t.model.databases where name.range(of: db, options: [.caseInsensitive, .anchored]) != nil { t.model.load(name) }
            } }
        }
        reloadAll()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            focusList()
            if outline.selectedRow < 0, let first = firstEntryRow() { outline.selectRowIndexes([first], byExtendingSelection: false) }
            return true
        case #selector(NSResponder.insertNewline(_:)):
            openSelected(inNewTab: false)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !filterText.isEmpty { setFilter("") }
            setFilterVisible(false)
            focusList()
            return true
        default:
            return false
        }
    }

    // MARK: Outline data

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        switch item {
        case nil: return top.count
        case let f as SidebarFolder: return f.shown.count
        case let c as SidebarConnection:
            if let t = c.tree, c.phase == .connected || c.phase == .reconnecting || !t.top.isEmpty { return t.top.count }
            return c.phase == .disconnected ? 0 : 1
        case let g as SidebarSystemGroup: return g.shown.count
        case let d as SidebarDatabase: return d.shown.isEmpty && filterText.isEmpty ? 1 : d.shown.count
        case let s as SidebarSection: return s.shown.count
        case let e as SidebarEntry: return e.table == nil ? 0 : max(1, e.children.count)
        case let f as SidebarDetailFolder: return f.items.count
        default: return 0
        }
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        switch item {
        case nil: return top[index]
        case let f as SidebarFolder: return f.shown[index]
        case let c as SidebarConnection:
            if let t = c.tree, index < t.top.count, c.phase == .connected || c.phase == .reconnecting || !t.top.isEmpty { return t.top[index] }
            return c.placeholder
        case let g as SidebarSystemGroup: return g.shown[index]
        case let d as SidebarDatabase: return d.shown.isEmpty ? d.placeholder : d.shown[index]
        case let s as SidebarSection: return s.shown[index]
        case let e as SidebarEntry: return e.children.isEmpty ? e.placeholder : e.children[index]
        case let f as SidebarDetailFolder: return f.items[index]
        default: return NSNull()
        }
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        switch item {
        case is SidebarFolder, is SidebarConnection, is SidebarSystemGroup, is SidebarDatabase, is SidebarSection,
             is SidebarDetailFolder:
            return true
        case let e as SidebarEntry: return e.table != nil
        default: return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        !(item is SidebarPlaceholder) || (item as? SidebarPlaceholder)?.isError == true
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        ShellTheme.Metrics.sidebarRowHeight
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        outlineView.makeView(withIdentifier: .init("sidebar.row"), owner: nil) as? SidebarRowView ?? {
            let r = SidebarRowView()
            r.identifier = .init("sidebar.row")
            return r
        }()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let c = item as? SidebarConnection {
            let cell = outlineView.makeView(withIdentifier: ConnectionCell.reuse, owner: self) as? ConnectionCell ?? ConnectionCell()
            cell.identifier = ConnectionCell.reuse
            cell.configure(c, count: countText(c))
            return cell
        }
        let cell = outlineView.makeView(withIdentifier: SidebarEntryCell.reuse, owner: self) as? SidebarEntryCell ?? SidebarEntryCell()
        cell.identifier = SidebarEntryCell.reuse
        let C = ShellTheme.Colors.self
        switch item {
        case let f as SidebarFolder:
            cell.configure(symbol: "folder", tint: C.folderGlyph, name: f.name, count: "\(f.shown.count)", style: .plain)
        case let g as SidebarSystemGroup:
            cell.configure(symbol: "gearshape.2", tint: C.textTertiary, name: "system schemas", count: "\(g.shown.count)", style: .dim)
            cell.toolTip = "information_schema, mysql, performance_schema and sys"
        case let d as SidebarDatabase:
            let current = d.name == connections[d.connection]?.tree?.model.currentDatabase
            cell.configure(symbol: "square.stack.3d.up", tint: d.isSystem ? C.textTertiary : C.objectGlyph, name: d.name,
                           count: nil, style: d.isSystem ? .dim : (current ? .strong : .plain))
            cell.toolTip = current ? "\(d.name) — new consoles start here" : d.name
        case let s as SidebarSection:
            let count = s.shown.count == s.all.count ? "\(s.all.count)" : "\(s.shown.count) of \(s.all.count)"
            cell.configure(symbol: "folder", tint: s.kind == .views ? C.viewsGlyph : C.folderGlyph, name: s.kind.title,
                           count: count, style: .plain)
        case let p as SidebarPlaceholder:
            cell.configure(symbol: p.isError ? "exclamationmark.triangle.fill" : nil, tint: .systemRed, name: p.text, count: nil,
                           style: p.isError ? .error : .placeholder)
            cell.toolTip = p.isError ? "\(p.text)\nDouble-click to try again." : nil
        case let e as SidebarEntry:
            let kind: SidebarSection.Kind
            switch e.payload {
            case .table(let t): kind = t.kind == .view ? .views : .tables
            case .routine: kind = .routines
            }
            cell.configure(symbol: kind.symbol, tint: C.objectGlyph, name: e.name.text, positions: e.positions,
                           count: showRowEstimates ? e.rowsText : nil, style: .plain)
            cell.toolTip = "\(e.database).\(e.name.text)"
        case let col as SidebarColumn:
            let c = col.column
            cell.configure(symbol: c.isPrimaryKey ? "key.fill" : "rectangle.split.1x2", tint: c.isPrimaryKey ? Theme.Colors.keyIcon : C.textTertiary,
                           name: c.name, count: nil, detail: c.columnType + (c.isNullable ? "" : " not null"), style: .plain, small: true)
            cell.toolTip = c.comment.isEmpty ? nil : c.comment
        case let f as SidebarDetailFolder:
            cell.configure(symbol: "folder", tint: C.folderGlyph, name: f.title, count: "\(f.items.count)", style: .plain)
        case let d as SidebarDetail:
            cell.configure(symbol: d.symbol, tint: C.textTertiary, name: d.name, count: nil, detail: d.detail, style: .plain, small: true)
        default:
            return nil
        }
        return cell
    }

    /// `3`, or `1 of 3` while only some databases are read. Kept from the last connect for disconnected ones.
    private func countText(_ c: SidebarConnection) -> String? {
        if let t = c.tree, !t.model.databases.isEmpty {
            let total = t.model.userDatabases.count
            if !filterText.isEmpty {
                let shown = t.top.filter { $0 is SidebarDatabase }.count
                return shown == total ? "\(total)" : "\(shown) of \(total)"
            }
            let loaded = t.model.userDatabases.filter { t.model.contents(of: $0)?.state == .loaded }.count
            return loaded > 0 && loaded < total ? "\(loaded) of \(total)" : "\(total)"
        }
        return AppServices.shared?.preferences.string("explorer.count.\(c.id.uuidString)")
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        switch notification.userInfo?["NSObject"] {
        case let d as SidebarDatabase:
            connections[d.connection]?.tree?.model.load(d.name)
        case let e as SidebarEntry:
            if let t = e.table { connections[e.connection]?.tree?.model.loadStructure(t) }
        default: break
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        // Expanding a connection that is not connected connects it.
        if let c = item as? SidebarConnection, !applyingTree, c.tree == nil, c.phase != .connecting {
            delegate?.sidebar(self, connect: c.profile)
            return c.phase != .disconnected
        }
        return true
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !applyingTree, filterText.isEmpty else { return }
        switch notification.userInfo?["NSObject"] {
        case let c as SidebarConnection:
            expandedConnections.insert(c.id)
            saveExpansion()
            if let t = c.tree {
                applyingTree = true
                expandTree(t)
                applyingTree = false
            }
        case let f as SidebarFolder:
            collapsedFolders.remove(f.name)
            saveExpansion()
        case let d as SidebarDatabase:
            guard let t = connections[d.connection]?.tree else { return }
            t.expandedDatabases.insert(d.name)
            applyingTree = true
            expandChildren(of: d, tree: t)
            applyingTree = false
            saveExpansion(t)
        case let s as SidebarSection:
            guard let t = connections[s.connection]?.tree else { return }
            t.collapsedSections.remove(s.key)
            saveExpansion(t)
        case let e as SidebarEntry:
            guard let t = connections[e.connection]?.tree else { return }
            t.expandedTables.insert(e.id)
            saveExpansion(t)
        case let g as SidebarSystemGroup:
            guard let t = connections[g.connection]?.tree else { return }
            t.systemExpanded = true
            saveExpansion(t)
        default: return
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !applyingTree, filterText.isEmpty else { return }
        switch notification.userInfo?["NSObject"] {
        case let c as SidebarConnection:
            expandedConnections.remove(c.id)
            saveExpansion()
        case let f as SidebarFolder:
            collapsedFolders.insert(f.name)
            saveExpansion()
        case let d as SidebarDatabase:
            guard let t = connections[d.connection]?.tree else { return }
            t.expandedDatabases.remove(d.name)
            saveExpansion(t)
        case let s as SidebarSection:
            guard let t = connections[s.connection]?.tree else { return }
            t.collapsedSections.insert(s.key)
            saveExpansion(t)
        case let e as SidebarEntry:
            guard let t = connections[e.connection]?.tree else { return }
            t.expandedTables.remove(e.id)
            saveExpansion(t)
        case let g as SidebarSystemGroup:
            guard let t = connections[g.connection]?.tree else { return }
            t.systemExpanded = false
            saveExpansion(t)
        default: return
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if let (conn, db) = selectedDatabase(), let model = connections[conn]?.tree?.model, db != model.currentDatabase {
            delegate?.sidebar(self, didSelectDatabase: db, connection: conn)
        }
        delegate?.sidebarSelectionDidChange(self)
        toolbar.validate()
    }

    // MARK: Selection

    private func selectedEntry() -> SidebarEntry? {
        let row = outline.selectedRow
        guard row >= 0 else { return nil }
        if let e = outline.item(atRow: row) as? SidebarEntry { return e }
        // A column (or index) row stands for its table.
        var item = outline.parent(forItem: outline.item(atRow: row))
        while let i = item {
            if let e = i as? SidebarEntry { return e }
            item = outline.parent(forItem: i)
        }
        return nil
    }

    /// The connection of the selected row (or of `row`).
    func selectedConnection(row: Int? = nil) -> UUID? {
        let r = row ?? outline.selectedRow
        guard r >= 0 else { return nil }
        var item: Any? = outline.item(atRow: r)
        while let i = item {
            switch i {
            case let c as SidebarConnection: return c.id
            case let d as SidebarDatabase: return d.connection
            case let s as SidebarSection: return s.connection
            case let e as SidebarEntry: return e.connection
            case let p as SidebarPlaceholder: return p.connection
            case let g as SidebarSystemGroup: return g.connection
            default: item = outline.parent(forItem: i)
            }
        }
        return nil
    }

    /// The connection and database of the selected row (a database, or anything inside one).
    func selectedDatabase(row: Int? = nil) -> (UUID, String)? {
        let r = row ?? outline.selectedRow
        guard r >= 0 else { return nil }
        switch outline.item(atRow: r) {
        case let d as SidebarDatabase: return (d.connection, d.name)
        case let s as SidebarSection: return (s.connection, s.database)
        case let e as SidebarEntry: return (e.connection, e.database)
        case let p as SidebarPlaceholder: return p.database.map { (p.connection, $0) }
        default:
            if let e = selectedEntry() { return (e.connection, e.database) }
            return nil
        }
    }

    /// The selected table (a table row or anything inside it).
    var selectedTable: (UUID, TableSummary)? {
        guard let e = selectedEntry(), let t = e.table else { return nil }
        return (e.connection, t)
    }

    /// Breadcrumb steps for the tree selection (after "Database").
    func selectedBreadcrumb() -> [BreadcrumbSegment] {
        guard let id = selectedConnection(), let c = connections[id] else { return [] }
        var out = [BreadcrumbSegment(title: c.profile.name, path: .connection(id))]
        let row = outline.selectedRow
        guard let (_, db) = selectedDatabase() else { return out }
        out.append(BreadcrumbSegment(title: db, path: .database(id, db)))
        var section: SidebarSection?
        if let s = outline.item(atRow: row) as? SidebarSection { section = s }
        if let e = selectedEntry() { section = outline.parent(forItem: e) as? SidebarSection }
        if let s = section { out.append(BreadcrumbSegment(title: s.kind.title, path: .folder(id, db, s.kind))) }
        if let e = selectedEntry(), let s = section {
            out.append(BreadcrumbSegment(title: e.name.text, symbol: s.kind.symbol, path: .object(id, db, e.name.text)))
        }
        return out
    }

    /// Expands down to `path` and selects it (a breadcrumb click).
    func reveal(_ path: TreePath) {
        switch path {
        case .root:
            if outline.numberOfRows > 0 { outline.scrollRowToVisible(0) }
        case .connection(let id):
            reveal(connection: id, expand: false)
        case .database(let id, let db):
            guard let t = connections[id]?.tree, let node = t.nodes[db], let c = connections[id] else { return }
            outline.expandItem(c)
            if node.isSystem { outline.expandItem(t.systemGroup) }
            selectAndShow(node)
        case .folder(let id, let db, let kind):
            guard let c = connections[id], let t = c.tree, let node = t.nodes[db] else { return }
            outline.expandItem(c)
            if node.isSystem { outline.expandItem(t.systemGroup) }
            t.model.load(db)
            outline.expandItem(node)
            if let s = node.shown.first(where: { $0.kind == kind }) { selectAndShow(s) } else { selectAndShow(node) }
        case .object(let id, let db, let name):
            guard let c = connections[id], let t = c.tree, let node = t.nodes[db] else { return }
            outline.expandItem(c)
            if node.isSystem { outline.expandItem(t.systemGroup) }
            t.model.load(db)
            outline.expandItem(node)
            for s in node.shown {
                if let e = s.shown.first(where: { $0.name.text == name }) {
                    outline.expandItem(s)
                    selectAndShow(e)
                    return
                }
            }
            selectAndShow(node)
        }
    }

    private func selectAndShow(_ item: AnyObject) {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    @objc private func openClicked() {
        let row = outline.clickedRow
        guard row >= 0 else { return }
        activate(row: row, inNewTab: false)
    }

    private func openSelected(inNewTab: Bool) {
        let row = outline.selectedRow
        guard row >= 0 else { return }
        activate(row: row, inNewTab: inNewTab)
    }

    private func activate(row: Int, inNewTab: Bool) {
        let item = outline.item(atRow: row)
        if let entry = item as? SidebarEntry {
            open(entry, inNewTab: inNewTab)
        } else if let c = item as? SidebarConnection, c.tree == nil {
            delegate?.sidebar(self, connect: c.profile)
        } else if let p = item as? SidebarPlaceholder, p.isError, p.database == nil, let c = connections[p.connection] {
            delegate?.sidebar(self, connect: c.profile)
        } else if item is SidebarColumn || item is SidebarDetail, let e = selectedEntry() {
            open(e, inNewTab: inNewTab)
        } else if let item, outline.isExpandable(item) {
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        }
    }

    private func open(_ entry: SidebarEntry, inNewTab: Bool) {
        switch entry.payload {
        case .table(let t):
            delegate?.sidebar(self, open: t, connection: entry.connection, inNewTab: inNewTab)
        case .routine(let r):
            let keyword = r.kind == .procedure ? "PROCEDURE" : "FUNCTION"
            delegate?.sidebar(self, openQuery: "SHOW CREATE \(keyword) \(SQLQuote.qualified(database: r.database, table: r.name));",
                              connection: entry.connection)
        }
    }

    // MARK: Explorer icon row

    fileprivate var selectedProfile: ConnectionProfile? { selectedConnection().flatMap { connections[$0]?.profile } }
    fileprivate var selectedIsConnected: Bool { selectedConnection().flatMap { connections[$0]?.tree } != nil }

    fileprivate func toolbarNewConsole() {
        if let p = selectedProfile {
            if let (conn, db) = selectedDatabase(), connections[conn]?.tree != nil {
                delegate?.sidebar(self, newConsoleIn: db, sql: nil, connection: conn)
            } else {
                delegate?.sidebar(self, perform: .newConsole, on: p)
            }
        } else {
            NSApp.sendAction(#selector(DataArmWorkspaceCommands.newQueryTab(_:)), to: nil, from: self)
        }
    }
    fileprivate func toolbarEdit() { if let p = selectedProfile { delegate?.sidebar(self, perform: .edit, on: p) } }
    fileprivate func toolbarRefresh() {
        if let (conn, db) = selectedDatabase(), let model = connections[conn]?.tree?.model {
            Task { await model.refresh(db) }
        } else if let p = selectedProfile {
            delegate?.sidebar(self, perform: .refresh, on: p)
        } else {
            delegate?.sidebar(self, reload: nil)
        }
    }
    fileprivate func toolbarDisconnect() { if let p = selectedProfile, selectedIsConnected { delegate?.sidebar(self, perform: .disconnect, on: p) } }
    fileprivate func toolbarDDL() {
        if let (conn, t) = selectedTable { delegate?.sidebar(self, showStructureOf: t, connection: conn) }
    }
    fileprivate func toolbarJump() { delegate?.sidebarJumpToConsoles(self, connection: selectedConnection()) }

    fileprivate func viewOptionsMenu() -> NSMenu {
        let menu = NSMenu()
        func toggle(_ title: String, _ on: Bool, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.state = on ? .on : .off
            menu.addItem(mi)
        }
        toggle("Show System Schemas", showSystem, #selector(toggleSystem))
        toggle("Show Row Estimates", showRowEstimates, #selector(toggleEstimates))
        menu.addItem(.separator())
        let env = NSMenuItem(title: "Environment", action: nil, keyEquivalent: "")
        let envMenu = NSMenu()
        let choices: [(String, ConnectionEnvironment?)] = [("All", nil), ("Local", .local), ("Dev", .development),
                                                           ("Staging", .staging), ("Production", .production)]
        for (t, e) in choices {
            let mi = NSMenuItem(title: t, action: #selector(pickEnv(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = e?.rawValue ?? "all"
            mi.state = envFilter == e ? .on : .off
            envMenu.addItem(mi)
        }
        env.submenu = envMenu
        menu.addItem(env)
        let sort = NSMenuItem(title: "Sort", action: nil, keyEquivalent: "")
        let sortMenu = NSMenu()
        for (t, byName) in [("As Saved", false), ("By Name", true)] {
            let mi = NSMenuItem(title: t, action: #selector(pickSort(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = byName ? 1 : 0
            mi.state = sortByName == byName ? .on : .off
            sortMenu.addItem(mi)
        }
        sort.submenu = sortMenu
        menu.addItem(sort)
        menu.addItem(.separator())
        let filter = NSMenuItem(title: "Filter…", action: #selector(showFilterFromMenu), keyEquivalent: "f")
        filter.keyEquivalentModifierMask = [.command, .shift]
        filter.target = self
        menu.addItem(filter)
        return menu
    }

    @objc private func toggleSystem() {
        showSystem.toggle()
        AppServices.shared?.preferences.set(showSystem ? "on" : "off", for: "explorer.showSystem")
        reloadAll()
    }
    @objc private func toggleEstimates() {
        showRowEstimates.toggle()
        AppServices.shared?.preferences.set(showRowEstimates ? "on" : "off", for: "explorer.rowEstimates")
        outline.reloadData(forRowIndexes: IndexSet(0..<outline.numberOfRows), columnIndexes: [0])
    }
    @objc private func pickEnv(_ sender: NSMenuItem) {
        setEnvironmentFilter((sender.representedObject as? String).flatMap(ConnectionEnvironment.init(rawValue:)))
    }
    @objc private func pickSort(_ sender: NSMenuItem) {
        sortByName = sender.tag == 1
        AppServices.shared?.preferences.set(sortByName ? "name" : "saved", for: "explorer.sort")
        reloadAll()
    }
    @objc private func showFilterFromMenu() { focusFilter() }

    // MARK: Context menu (built by the main window: TreeMenu.swift)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let node = node(atRow: row) else { return }
        if !outline.selectedRowIndexes.contains(row) { outline.selectRowIndexes([row], byExtendingSelection: false) }
        let picked = selectedNodes
        if picked.count > 1, let multi = delegate?.sidebar(self, menuItemsForSelection: picked) {
            for item in multi { menu.addItem(item) }
            return
        }
        delegate?.sidebar(self, fill: menu, for: node, forMenuBar: false)
    }

    /// The node of a row (nil for placeholders and detail rows).
    func node(atRow row: Int) -> TreeNode? {
        guard row >= 0 else { return nil }
        switch outline.item(atRow: row) {
        case let f as SidebarFolder: return .folder(f.name)
        case let c as SidebarConnection: return .connection(c.profile)
        case let d as SidebarDatabase: return .database(d.connection, d.name)
        case let s as SidebarSection: return .section(s.connection, s.database, s.kind)
        case let e as SidebarEntry:
            switch e.payload {
            case .table(let t): return .table(e.connection, t)
            case .routine(let r): return .routine(e.connection, r)
            }
        case let c as SidebarColumn:
            guard let e = outline.parent(forItem: c) as? SidebarEntry, let t = e.table else { return nil }
            return .column(e.connection, t, c.column)
        default: return nil
        }
    }

    /// The selected row's node, for the menu bar's Database menu.
    var selectedNode: TreeNode? { node(atRow: outline.selectedRow) }
    /// Every selected row's node (tables can be picked together).
    var selectedNodes: [TreeNode] { outline.selectedRowIndexes.compactMap { node(atRow: $0) } }

    func showDocumentation() {
        let row = outline.selectedRow
        guard row >= 0, let node = node(atRow: row) else { NSSound.beep(); return }
        delegate?.sidebar(self, showDocumentationFor: node, at: outline.rect(ofRow: row), in: outline)
    }

    // MARK: Inline rename

    private var renaming: (field: NSTextField, node: TreeNode, original: String)?

    /// Rename… (⇧F6): edits the row's name in place. Connections, folders and tables can be renamed.
    func beginRename() {
        let row = outline.selectedRow
        guard row >= 0, let node = node(atRow: row),
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView, let field = cell.textField else { NSSound.beep(); return }
        let original: String
        switch node {
        case .connection(let p): original = p.name
        case .folder(let f): original = f
        case .table(_, let t): original = t.name
        default: NSSound.beep(); return
        }
        renaming = (field, node, original)
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        field.stringValue = original
        field.font = ShellTheme.Fonts.chrome
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let r = renaming, (obj.object as? NSTextField) === r.field {
            renaming = nil
            r.field.isEditable = false
            r.field.isSelectable = false
            let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
            let name = r.field.stringValue.trimmingCharacters(in: .whitespaces)
            let row = outline.selectedRow
            if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
            focusList()
            if movement != NSTextMovement.cancel.rawValue, !name.isEmpty, name != r.original {
                delegate?.sidebar(self, rename: r.node, to: name)
            }
            return
        }
        if filterField.stringValue.isEmpty { setFilterVisible(false) }
    }

    func refreshAfterProfileChange() { reloadAll() }

    static func selectStatement(_ t: TableSummary) -> String {
        "SELECT * FROM \(SQLQuote.qualified(database: t.database, table: t.name)) LIMIT 1000;"
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    // MARK: For the self-test and the screenshots

    var visibleConnectionNames: [String] {
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? SidebarConnection)?.profile.name }
    }

    func visibleDatabaseNames(connection: UUID) -> [String] {
        (0..<outline.numberOfRows).compactMap { row in
            (outline.item(atRow: row) as? SidebarDatabase).flatMap { $0.connection == connection ? $0.name : nil }
        }
    }

    var visibleEntryNames: [String] {
        (0..<outline.numberOfRows).compactMap { row in
            (outline.item(atRow: row) as? SidebarEntry).map { "\($0.database).\($0.name.text)" }
        }
    }

    /// Columns shown under `database.table`.
    func visibleColumnNames(of qualified: String) -> [String] {
        (0..<outline.numberOfRows).compactMap { row -> String? in
            guard let c = outline.item(atRow: row) as? SidebarColumn,
                  let e = outline.parent(forItem: c) as? SidebarEntry, "\(e.database).\(e.name.text)" == qualified else { return nil }
            return c.column.name
        }
    }

    /// The folders and connections as an indented list (two spaces per level), for the self-test.
    var debugTreeRows: [String] {
        (0..<outline.numberOfRows).compactMap { row -> String? in
            let pad = String(repeating: "  ", count: outline.level(forRow: row))
            switch outline.item(atRow: row) {
            case let f as SidebarFolder: return pad + f.name
            case let c as SidebarConnection: return pad + c.profile.name
            default: return nil
            }
        }
    }

    /// The marks at the right of a connection row, and the row's tooltip.
    func debugMarks(of id: UUID) -> (badges: [String], tooltip: String?)? {
        guard let c = connections[id] else { return nil }
        let row = outline.row(forItem: c)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ConnectionCell else { return nil }
        return (cell.debugBadgeNames, cell.toolTip)
    }

    /// Every row's text as drawn (connections, folders, entries, columns), for screenshots and the self-test.
    var visibleRowTitles: [String] {
        (0..<outline.numberOfRows).compactMap { (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
    }

    func isExpanded(database: String, connection: UUID) -> Bool {
        connections[connection]?.tree?.nodes[database].map { outline.isItemExpanded($0) } ?? false
    }

    func isExpanded(connection: UUID) -> Bool { connections[connection].map { outline.isItemExpanded($0) } ?? false }

    /// Remembered as expanded (it opens when connected), whether or not it is connected now.
    func isRemembered(connection: UUID) -> Bool { expandedConnections.contains(connection) }

    func expand(database: String, connection: UUID) {
        guard let t = connections[connection]?.tree, let n = t.nodes[database] else { return }
        if n.isSystem { outline.expandItem(t.systemGroup) }
        t.model.load(database)
        outline.expandItem(n)
    }

    /// Expands `database.table` to its columns (reads them if needed).
    func expandTable(_ qualified: String, connection: UUID) {
        for row in 0..<outline.numberOfRows {
            if let e = outline.item(atRow: row) as? SidebarEntry, e.connection == connection, "\(e.database).\(e.name.text)" == qualified {
                outline.expandItem(e)
                return
            }
        }
    }

    func selectEntry(_ qualified: String) -> Bool {
        for row in 0..<outline.numberOfRows {
            if let e = outline.item(atRow: row) as? SidebarEntry, "\(e.database).\(e.name.text)" == qualified {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                return true
            }
        }
        return false
    }

    var selectedEntryName: String? {
        guard let e = outline.item(atRow: outline.selectedRow) as? SidebarEntry else { return nil }
        return "\(e.database).\(e.name.text)"
    }
}

// MARK: Explorer icon row

/// The row of small icon buttons under "Database Explorer", as in DataGrip, mapped to our actions.
@MainActor
private final class ExplorerToolbar: NSStackView {
    weak var owner: SidebarViewController? { didSet { validate() } }

    private let add = HeaderIconButton(symbol: "plus", tip: "New Connection, Console or Import", size: 14)
    private let edit = HeaderIconButton(symbol: "slider.horizontal.3", tip: "Connection Properties", size: 13)
    private let refresh = HeaderIconButton(symbol: "arrow.clockwise", tip: "Refresh (⌘R)", size: 13)
    private let disconnect = HeaderIconButton(symbol: "stop.circle", tip: "Disconnect", size: 13)
    private let console = HeaderIconButton(symbol: "apple.terminal", tip: "New Console (⌘T)", size: 13)
    private let openTable = HeaderIconButton(symbol: "tablecells", tip: "Open Table (⌘P)", size: 13)
    private let ddl = DDLButton()
    private let jump = HeaderIconButton(symbol: "arrow.turn.down.right", tip: "Jump to Console", size: 13)
    private let options = HeaderIconButton(symbol: "eye", tip: "View Options", size: 13)

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 2
        alignment = .centerY
        func sep() -> NSView {
            let v = HairlineView()
            v.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([v.widthAnchor.constraint(equalToConstant: 1), v.heightAnchor.constraint(equalToConstant: 16)])
            return v
        }
        let views: [NSView] = [add, edit, refresh, disconnect, sep(), console, openTable, ddl, jump, sep(), options]
        for v in views { addArrangedSubview(v) }
        for v in views.compactMap({ $0 as? HeaderIconButton }) { v.side = 26; v.target = self }
        setCustomSpacing(6, after: disconnect)
        setCustomSpacing(6, after: jump)
        for (i, v) in views.enumerated() where v is HairlineView {
            if i > 0 { setCustomSpacing(6, after: views[i - 1]) }
        }
        add.action = #selector(addClicked(_:))
        edit.action = #selector(editClicked)
        refresh.action = #selector(refreshClicked)
        disconnect.action = #selector(disconnectClicked)
        console.action = #selector(consoleClicked)
        openTable.action = #selector(openTableClicked)
        ddl.target = self
        ddl.action = #selector(ddlClicked)
        jump.action = #selector(jumpClicked)
        options.action = #selector(optionsClicked(_:))
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Database Explorer actions")
    }
    required init?(coder: NSCoder) { fatalError() }

    func validate() {
        guard let owner else { return }
        let hasConnection = owner.selectedProfile != nil
        let connected = owner.selectedIsConnected
        edit.isEnabled = hasConnection
        disconnect.isEnabled = connected
        disconnect.tint = connected ? .systemRed : nil
        ddl.isEnabled = owner.selectedTable != nil
        refresh.isEnabled = true
    }

    @objc private func addClicked(_ sender: NSButton) {
        makeAddMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    /// The "+" menu. Its own function so a test can read the items.
    func makeAddMenu() -> NSMenu {
        let menu = NSMenu()
        let new = NSMenuItem(title: "New Connection…", action: #selector(DataArmAppCommands.newConnection(_:)), keyEquivalent: "")
        menu.addItem(new)
        let console = NSMenuItem(title: "New Console", action: #selector(consoleClicked), keyEquivalent: "")
        console.target = self
        menu.addItem(console)
        menu.addItem(.separator())
        let imp = NSMenuItem(title: "Import from DataGrip…", action: #selector(SidebarViewController.importDataGrip), keyEquivalent: "")
        imp.target = owner
        menu.addItem(imp)
        let wb = NSMenuItem(title: "Import from MySQL Workbench…", action: #selector(SidebarViewController.importWorkbench), keyEquivalent: "")
        wb.target = owner
        menu.addItem(wb)
        return menu
    }
    @objc private func editClicked() { owner?.toolbarEdit() }
    @objc private func refreshClicked() { owner?.toolbarRefresh() }
    @objc private func disconnectClicked() { owner?.toolbarDisconnect() }
    @objc private func consoleClicked() { owner?.toolbarNewConsole() }
    @objc private func openTableClicked() { NSApp.sendAction(#selector(DataArmWorkspaceCommands.openTable(_:)), to: nil, from: self) }
    @objc private func ddlClicked() { owner?.toolbarDDL() }
    @objc private func jumpClicked() { owner?.toolbarJump() }
    @objc private func optionsClicked(_ sender: NSButton) {
        owner?.viewOptionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }
}

/// "DDL" as a text button in the icon row: the selected table's structure.
private final class DDLButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    init() {
        super.init(frame: .zero)
        isBordered = false
        attributedTitle = NSAttributedString(string: "DDL", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: ShellTheme.Colors.iconTint,
        ])
        toolTip = "DDL and structure of the selected table"
        setAccessibilityLabel("DDL")
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 26) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        if hovering && isEnabled {
            ShellTheme.Colors.buttonHover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        alphaValue = isEnabled ? 1 : 0.45
        super.draw(dirtyRect)
    }
}

// MARK: Cells

/// A connection row: glyph (with a green dot when connected), name, outlined database count; at the right edge
/// the connection colour, PROD, lock, SSH, and a spinner while connecting.
private final class ConnectionCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("sidebar.connection")
    private let glyph = ConnectionGlyph()
    private let name = NSTextField(labelWithString: "")
    private let count = CountBadge()
    private let badges = NSStackView()
    private let dot = ColorDot()
    private let spinner = NSProgressIndicator()
    private let refreshSpinner = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.font = ShellTheme.Fonts.chrome
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        badges.orientation = .horizontal
        badges.spacing = 4
        badges.setContentHuggingPriority(.required, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        refreshSpinner.style = .spinning
        refreshSpinner.controlSize = .small
        refreshSpinner.isDisplayedWhenStopped = false
        refreshSpinner.isHidden = true
        refreshSpinner.toolTip = "Refreshing…"
        for v in [glyph, name, count, badges, dot, spinner, refreshSpinner] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        textField = name
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 16),
            glyph.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            count.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6),
            count.centerYAnchor.constraint(equalTo: centerYAnchor),
            badges.leadingAnchor.constraint(greaterThanOrEqualTo: count.trailingAnchor, constant: 6),
            badges.trailingAnchor.constraint(equalTo: dot.leadingAnchor, constant: -7),
            badges.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            spinner.centerXAnchor.constraint(equalTo: glyph.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            // Fixed size, and nothing else is tied to it, so the row looks the same with or without it.
            refreshSpinner.trailingAnchor.constraint(equalTo: badges.leadingAnchor, constant: -4),
            refreshSpinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            refreshSpinner.widthAnchor.constraint(equalToConstant: 14),
            refreshSpinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// What the right-hand marks are, as words.
    var debugBadgeNames: [String] {
        badges.arrangedSubviews.map { v in
            switch v {
            case is WriteMark: return "RW"
            case let m as MiniPill: return m.label
            case let i as NSImageView: return i.toolTip ?? "icon"
            default: return "?"
            }
        }
    }

    @MainActor
    func configure(_ c: SidebarConnection, count text: String?) {
        let p = c.profile
        dot.color = Theme.Colors.connection(p.color)
        dot.toolTip = "Connection colour"
        name.stringValue = p.name
        name.textColor = ShellTheme.Colors.textPrimary
        count.text = text
        count.isHidden = text == nil
        count.toolTip = text.map { $0.contains("of") ? "\($0) databases shown" : "\($0) databases" }
        for v in badges.arrangedSubviews { v.removeFromSuperview() }
        func symbol(_ s: String, _ tip: String, color: NSColor = ShellTheme.Colors.textTertiary) {
            let v = NSImageView(image: ShellTheme.symbol(s, size: 10, description: tip) ?? NSImage())
            v.contentTintColor = color
            v.toolTip = tip
            badges.addArrangedSubview(v)
        }
        // Mark the exception: an idle row shows only its dot, plus a quiet mark when it can write to production.
        // What is connected shows its environment tag (outline) and the lock.
        let idle = c.phase == .disconnected
        let writesProduction = p.environment == .production && !p.readOnly
        if !idle {
            if p.environment == .production {
                badges.addArrangedSubview(MiniPill(text: "PROD", color: .systemRed, outline: true))
            } else if p.environment == .staging {
                badges.addArrangedSubview(MiniPill(text: "STG", color: .systemOrange, outline: true))
            }
            if p.readOnly { symbol("lock.fill", "Read-only", color: .secondaryLabelColor) }
            if p.ssh != nil { symbol("network", "Through SSH") }
        }
        if writesProduction { badges.addArrangedSubview(WriteMark()) }
        spinner.stopAnimation(nil)
        // A stopped spinner still sits over the glyph and eats its tooltip.
        spinner.isHidden = true
        glyph.isHidden = false
        glyph.state = .idle
        if c.refreshShown {
            refreshSpinner.isHidden = false
            refreshSpinner.startAnimation(nil)
        } else {
            refreshSpinner.stopAnimation(nil)
            refreshSpinner.isHidden = true
        }
        let story = p.storyText
        defer { glyph.toolTip = { if case .connected = c.phase { return "Connected" }; if case .lost = c.phase { return "Connection lost" }; if case .failed = c.phase { return "Connection failed" }; return "Not connected" }() }
        switch c.phase {
        case .disconnected: toolTip = "\(story)\n\(p.name) — not connected. Expand to connect."
        case .connecting, .reconnecting:
            glyph.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
            toolTip = "\(story)\nConnecting…"
        case .connected: glyph.state = .connected; toolTip = "\(story)\n\(p.name) — connected"
        case .lost(let m): glyph.state = .failed; toolTip = "\(story)\nConnection lost. \(m)"
        case .failed(let m): glyph.state = .failed; toolTip = "\(story)\n\(m)"
        }
        setAccessibilityLabel("\(p.name), \(c.tree == nil ? "not connected" : "connected")"
                              + (p.environment == .production ? ", production" : ""))
    }
}

/// The connection glyph in the accent blue, with a small state dot at its corner (green connected, red failed).
private final class ConnectionGlyph: NSView {
    enum State { case idle, connected, failed }
    var state: State = .idle { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        if let image = ShellTheme.symbol("cylinder.split.1x2", size: 13, weight: .regular)?.tinted(ShellTheme.Colors.connectionGlyph) {
            let s = image.size
            image.draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
        }
        guard state != .idle else { return }
        let d: CGFloat = 6
        let r = NSRect(x: bounds.maxX - d, y: bounds.minY, width: d, height: d)
        ShellTheme.Colors.island.setFill()
        NSBezierPath(ovalIn: r.insetBy(dx: -1, dy: -1)).fill()
        (state == .connected ? ShellTheme.Colors.connected : ShellTheme.Colors.lost).setFill()
        NSBezierPath(ovalIn: r).fill()
    }
}

/// `3` / `1 of 3` in a thin rounded outline.
private final class CountBadge: NSView {
    var text: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var attrs: [NSAttributedString.Key: Any] {
        [.font: ShellTheme.Fonts.chromeSmall, .foregroundColor: ShellTheme.Colors.badgeText]
    }
    override var intrinsicContentSize: NSSize {
        let w = ceil(((text ?? "") as NSString).size(withAttributes: attrs).width)
        return NSSize(width: w + 9, height: 17)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let text else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5)
        ShellTheme.Colors.badgeBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

/// A tiny tinted label for the tree (PROD, STG): small enough to keep the name column clean.
private final class MiniPill: NSView {
    private let text: String
    var label: String { text }
    private let color: NSColor
    private let outline: Bool
    init(text: String, color: NSColor, outline: Bool = false) {
        self.text = text
        self.color = color
        self.outline = outline
        super.init(frame: .zero)
        setAccessibilityLabel(text == "PROD" ? "Production" : text)
        toolTip = text == "PROD" ? "Production" : text == "STG" ? "Staging" : text
    }
    required init?(coder: NSCoder) { fatalError() }
    private var attrs: [NSAttributedString.Key: Any] { [.font: NSFont.systemFont(ofSize: 8.5, weight: .heavy), .foregroundColor: color] }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((text as NSString).size(withAttributes: attrs).width) + 8, height: 14)
    }
    override func draw(_ dirtyRect: NSRect) {
        if outline {
            // Connected rows: the tag as outline text, quieter than a filled tag.
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            color.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else {
            color.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        }
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

/// A filled circle in a dynamic colour.
final class ColorDot: NSView {
    var color: NSColor = .tertiaryLabelColor { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill()
    }
}

private final class SidebarEntryCell: NSTableCellView {
    enum Style { case plain, strong, dim, placeholder, error }
    static let reuse = NSUserInterfaceItemIdentifier("sidebar.entry")
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private var iconWidth: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.lineBreakMode = .byTruncatingTail
        name.maximumNumberOfLines = 1
        name.cell?.usesSingleLineMode = true
        name.cell?.truncatesLastVisibleLine = true
        icon.imageScaling = .scaleProportionallyDown
        for v in [icon, name] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        imageView = icon
        textField = name
        iconWidth = icon.widthAnchor.constraint(equalToConstant: 16)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidth,
            icon.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
        ])
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// One line: glyph, name, then a dim count (`5`) or detail (`bigint unsigned`).
    func configure(symbol: String?, tint: NSColor, name text: String, positions: [Int] = [], count: String?, detail: String? = nil,
                   style: Style, small: Bool = false) {
        icon.image = symbol.flatMap { ShellTheme.symbol($0, size: small ? 11 : 13) }
        icon.contentTintColor = tint
        iconWidth.constant = symbol == nil ? 0 : 16
        toolTip = nil
        let base = ShellTheme.Fonts.chrome
        let font: NSFont
        let color: NSColor
        switch style {
        case .plain: font = base; color = ShellTheme.Colors.textPrimary
        case .strong: font = ShellTheme.Fonts.chromeMedium; color = ShellTheme.Colors.textPrimary
        case .dim: font = base; color = ShellTheme.Colors.textSecondary
        case .placeholder: font = ShellTheme.Fonts.chromeSmall; color = ShellTheme.Colors.textTertiary
        case .error: font = ShellTheme.Fonts.chromeSmall; color = .systemRed
        }
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attributed = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
        if !positions.isEmpty, text.utf8.count == text.utf16.count {
            let bold = NSFont(name: "Inter-Bold", size: 13) ?? NSFont.systemFont(ofSize: 13, weight: .bold)
            for p in positions where p < text.utf16.count {
                attributed.addAttribute(.font, value: bold, range: NSRange(location: p, length: 1))
                attributed.addAttribute(.foregroundColor, value: ShellTheme.Colors.accent, range: NSRange(location: p, length: 1))
            }
        }
        let note = count ?? detail
        if let note {
            attributed.append(NSAttributedString(string: "  " + note, attributes: [
                .font: ShellTheme.Fonts.chromeSmall, .foregroundColor: ShellTheme.Colors.textTertiary,
            ]))
        }
        name.attributedStringValue = attributed
    }
}
