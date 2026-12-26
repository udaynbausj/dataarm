import AppKit
import DataArmCore

/// The right sidebar, shaped like DataGrip's "Scratches and Consoles":
///
///     ▾ Scratches and Consoles
///       ▾ Database Consoles
///         ▾ ● Local Docker
///             console.sql [Local Docker]
///           ● orders-dev                 (no consoles: double-click makes console.sql)
///       ▸ Favourites                     (folders ▸ favourites)
///       ▸ History                        (Today / Yesterday / dates ▸ statements)
///
/// Every saved connection is listed (the left tree's environment filter applies), connected or not.
@MainActor
final class QuerySidePanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate,
    NSSearchFieldDelegate, NSTextFieldDelegate {
    /// Which part of the tree a command means. Kept for callers outside this folder.
    enum Page: Int { case scratchpads = 0, favourites = 1, history = 2 }

    /// Insert into the active console at the caret, replacing the selection.
    var onInsert: ((_ sql: String, _ favourite: SavedQuery?) -> Void)?
    var onOpenInNewTab: ((_ sql: String, _ favourite: SavedQuery?) -> Void)?
    /// Open console `id` of `connection` (connecting it first when needed).
    var onOpenScratchpad: ((_ id: UUID, _ connection: UUID) -> Void)?
    /// Unused: the tree lists every saved connection. Kept so the workspace's wiring still builds.
    var connectionsProvider: (() -> [(UUID, ConnectionProfile)])?
    /// Unused: New Console is handled here. Kept so the workspace's wiring still builds.
    var onNewScratchpad: (() -> Void)?
    /// A console was deleted or moved away; close its tab if it is open.
    var onDeletedScratchpad: ((UUID) -> Void)?
    /// The saved connections to list. Defaults to the left tree's (with its environment filter).
    var profilesProvider: (() -> [ConnectionProfile])?
    /// The console of the active tab (for Locate). Defaults to the workspace's active console.
    var activeConsoleProvider: (() -> (id: UUID, connection: UUID)?)?

    /// The active tab's connection: where History and Favourites come from, and where New Console goes.
    private(set) var connectionID: UUID
    let saved: SavedQueries
    /// Statements that are Favourites, as (connection or nil for every connection, text without extra white space).
    private(set) var favouriteKeys: [(UUID?, String)] = []
    /// Set when the app or a window came forward: the next reload also looks at the files on disk.
    private var rescanNext = false
    private(set) var page: Page = .scratchpads

    private let titleLabel = NSTextField(labelWithString: "Consoles")
    private var headerButtons: [NSButton] = []
    private let search = NSSearchField()
    let outline = ConsoleOutlineView()
    private let outlineScroll = NSScrollView()
    private let previewBar = PreviewHeaderView()
    private let preview = NSTextView()
    private let previewScroll = NSScrollView()
    private var previewHeight: NSLayoutConstraint!
    private let emptyLabel = NSTextField(labelWithString: "")

    private var root = ConsoleFolderNode(key: "root", title: "Scratches and Consoles", kind: .root)
    private var loadTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var renamingKey: String?
    private var folders: [String] = []
    /// Expansion the user chose, by key. Reloads restore it; a search expands everything that matches.
    private var expanded: Set<String> = QuerySettings.expandedKeys
    private var applying = false

    init(connectionID: UUID, history: QueryHistory?, saved: SavedQueries, scratchpads: ScratchpadStore?) {
        self.connectionID = connectionID
        self.saved = saved
        super.init(frame: .zero)
        build()
        let center = NotificationCenter.default
        for name in [Notification.Name.dataArmQueryHistoryDidChange, .dataArmSavedQueriesDidChange, .dataArmScratchpadsDidChange,
                     .dataArmConnectionPhaseDidChange, UserDefaults.didChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleReload() }
            })
        }
        // Files added or deleted by hand show up when the app or this window comes forward.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil, (note.object as? NSWindow).map({ $0 === self.window }) ?? true else { return }
                    self.rescanNext = true
                    self.scheduleReload()
                }
            })
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { reload() }
    }

    var workspace: WorkspaceWindowController? { window?.windowController as? WorkspaceWindowController }

    // MARK: Build

    private func build() {
        titleLabel.font = ConsoleTheme.panelTitleFont
        titleLabel.textColor = .labelColor
        let specs: [(String, String, Selector)] = [
            ("plus", "New Console", #selector(newConsoleClicked)),
            ("scope", "Locate the Active Console", #selector(locateClicked)),
            ("chevron.up.chevron.down", "Expand All", #selector(expandAllClicked)),
            ("arrow.down.right.and.arrow.up.left", "Collapse All", #selector(collapseAllClicked)),
            ("ellipsis", "Options", #selector(optionsClicked(_:))),
            ("minus", "Hide (⌥⌘0)", #selector(hideClicked)),
        ]
        headerButtons = specs.map { symbol, tip, action in
            let b = NSButton()
            b.title = ""
            b.isBordered = false
            b.bezelStyle = .regularSquare
            b.image = ShellTheme.symbol(symbol, size: ConsoleTheme.headerIconSize, description: tip)
            b.imageScaling = .scaleNone
            b.contentTintColor = .secondaryLabelColor
            b.toolTip = tip
            b.target = self
            b.action = action
            b.setAccessibilityLabel(tip)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            b.heightAnchor.constraint(equalToConstant: 22).isActive = true
            return b
        }
        let buttons = NSStackView(views: headerButtons)
        buttons.spacing = 2
        search.controlSize = .small
        search.placeholderString = "Search consoles, favourites, history"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged)

        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .custom
        outline.floatsGroupRows = false
        outline.indentationPerLevel = ConsoleTheme.indent
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.panel = self
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setAccessibilityLabel("Consoles")
        outlineScroll.documentView = outline
        outlineScroll.hasVerticalScroller = true
        outlineScroll.autohidesScrollers = true
        outlineScroll.drawsBackground = false
        outlineScroll.borderType = .noBorder

        preview.isEditable = false
        preview.isSelectable = true
        preview.isRichText = false
        preview.drawsBackground = false
        preview.textContainerInset = NSSize(width: 8, height: 6)
        preview.isVerticallyResizable = true
        preview.autoresizingMask = [.width]
        preview.textContainer?.widthTracksTextView = true
        preview.setAccessibilityLabel("SQL preview")
        previewScroll.documentView = preview
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.drawsBackground = false
        previewScroll.borderType = .noBorder
        previewBar.onToggle = { [weak self] in self?.togglePreview() }

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 3
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyLabel.isHidden = true

        for v in [titleLabel, buttons, search, outlineScroll, emptyLabel, previewBar, previewScroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let s = ShellTheme.Spacing.self
        previewHeight = previewScroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s.m),
            buttons.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -s.s),
            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: s.s),
            search.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 9),
            search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s.s),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -s.s),
            outlineScroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: s.xs),
            outlineScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            outlineScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            outlineScroll.bottomAnchor.constraint(equalTo: previewBar.topAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: outlineScroll.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: outlineScroll.topAnchor, constant: 40),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: outlineScroll.widthAnchor, constant: -32),
            previewBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewBar.heightAnchor.constraint(equalToConstant: 24),
            previewScroll.topAnchor.constraint(equalTo: previewBar.bottomAnchor),
            previewScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            previewHeight,
        ])
        setPreviewOpen(QueryStores.preferences?.string("consoles.preview") == "open")
        setAccessibilityRole(.group)
        setAccessibilityLabel("Consoles, Favourites and History")
        showPreview(nil)
    }

    // MARK: Workspace API

    /// The active tab moved to another connection.
    func setActiveConnection(_ id: UUID) {
        guard id != connectionID else { return }
        connectionID = id
        if window != nil { reload() }
    }

    /// A connection connected or disconnected.
    func connectionsChanged() { scheduleReload() }

    /// ⌃⌘H and the History button: expand that part of the tree and select its first row.
    func show(page: Page) {
        self.page = page
        let key = page == .history ? "history" : page == .favourites ? "favourites" : "consoles"
        expanded.formUnion(["root", key])
        if page == .history, let first = root.child(key)?.children.first as? ConsoleTreeNode { expanded.insert(first.key) }
        saveExpansion()
        reload { [weak self] in
            guard let self, let item = self.find(key) else { return }
            let row = self.outline.row(forItem: item)
            if row >= 0 {
                self.outline.selectRowIndexes([min(row + (page == .scratchpads ? 0 : 1), self.outline.numberOfRows - 1)],
                                              byExtendingSelection: false)
                self.outline.scrollRowToVisible(row)
            }
        }
    }

    func focusSearch() { window?.makeFirstResponder(search) }
    func focusList() { window?.makeFirstResponder(outline) }

    // MARK: Data

    func profiles() -> [ConnectionProfile] {
        if let p = profilesProvider { return p() }
        guard let wc = workspace else { return [] }
        let all = wc.sideTree.profiles
        guard let env = wc.sideTree.envFilter else { return all }
        return all.filter { $0.environment == env }
    }

    private var reloadScheduled = false
    private func scheduleReload() {
        guard window != nil || profilesProvider != nil, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.reloadScheduled = false
                self?.reload()
            }
        }
    }

    @objc private func searchChanged() { reload() }
    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSSearchField) === search { reload() }
    }

    /// The search box's text (the self-test types into it).
    var searchText: String {
        get { search.stringValue }
        set { search.stringValue = newValue; reload() }
    }

    func reload(then: (() -> Void)? = nil) {
        loadTask?.cancel()
        let needle = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let profiles = self.profiles()
        let active = connectionID
        let all = QuerySettings.treeShowsAllConnections
        let byRecent = QuerySettings.consolesByRecent
        let saved = self.saved
        let openIDs = Set(QueryTabs.openTabs.map(\.scratchpadID))
        let rescan = rescanNext
        rescanNext = false
        let names = Dictionary(profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let histories = (all ? profiles.map(\.id) : [active]).map { ($0, QueryStores.history(for: $0)) }
        loadTask = Task { [weak self] in
            func hit(_ s: String) -> Bool { needle.isEmpty || s.range(of: needle, options: .caseInsensitive) != nil }
            var consoles: [(ConnectionProfile, [Scratchpad])] = []
            for p in profiles {
                if rescan { _ = await QueryStores.consoles(for: p.id).rescan() }
                var pads = await QueryStores.consoles(for: p.id).all()
                QueryTabs.noteNames(pads.map(\.title), for: p.id)
                pads = pads.filter { hit($0.title) || hit($0.text) || hit(p.name) }
                pads.sort(by: byRecent ? { a, b in a.pinned != b.pinned ? a.pinned : a.updatedAt > b.updatedAt }
 : { a, b in
                    // Pinned first; then console.sql, console_1.sql, console_2.sql …, then the named ones A to Z.
                    if a.pinned != b.pinned { return a.pinned }
                    let x = ConsoleNaming.number(of: a.title) ?? Int.max, y = ConsoleNaming.number(of: b.title) ?? Int.max
                    return x != y ? x < y : a.title.localizedStandardCompare(b.title) == .orderedAscending
                })
                consoles.append((p, pads))
            }
            let favs = ((try? await all ? saved.all() : saved.queries(for: active)) ?? []).filter { hit($0.name) || hit($0.sql) }
            let folders = (try? await saved.folders()) ?? []
            let everyFavourite = ((try? await saved.all()) ?? []).map { ($0.connectionID, Self.normalised($0.sql)) }
            var entries: [(HistoryEntry, UUID)] = []
            for (id, h) in histories { entries += await h.search(needle, limit: 500).map { ($0, id) } }
            entries.sort { $0.0.executedAt > $1.0.executedAt }
            entries = Array(entries.prefix(500))
            guard let self, !Task.isCancelled else { return }
            let tree = Self.makeTree(consoles: consoles, open: openIDs, favourites: favs, history: entries, names: names,
                                     searching: !needle.isEmpty)
            self.folders = folders
            self.favouriteKeys = everyFavourite
            self.apply(tree, searching: !needle.isEmpty)
            then?()
        }
    }

    /// Waits for the current load. The self-test and screenshots use it.
    func waitForLoad() async { await loadTask?.value }

    nonisolated static func makeTree(consoles: [(ConnectionProfile, [Scratchpad])], open: Set<UUID>,
                                     favourites: [SavedQuery], history: [(HistoryEntry, UUID)], names: [UUID: String],
                                     searching: Bool) -> ConsoleFolderNode {
        let root = ConsoleFolderNode(key: "root", title: "Scratches and Consoles", kind: .root)
        let db = ConsoleFolderNode(key: "consoles", title: "Database Consoles", kind: .consoles)
        for (p, pads) in consoles where !searching || !pads.isEmpty {
            let c = ConsoleConnectionNode(profile: p)
            c.children = pads.map { ConsoleNode(pad: $0, connection: p, isOpen: open.contains($0.id)) }
            db.children.append(c)
        }
        let favs = ConsoleFolderNode(key: "favourites", title: "Favourites", kind: .favourites)
        favs.children = groupByFolder(favourites)
        let hist = ConsoleFolderNode(key: "history", title: "History", kind: .history)
        hist.children = groupByDay(history, names: names, showConnection: Set(history.map(\.1)).count > 1)
        root.children = [db, favs, hist]
        return root
    }

    nonisolated static func groupByDay(_ entries: [(HistoryEntry, UUID)], names: [UUID: String] = [:],
                                       showConnection: Bool = false, now: Date = Date()) -> [NSObject] {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .none
        var out: [ConsoleFolderNode] = []
        var currentDay: Date?
        for (e, id) in entries {
            let day = cal.startOfDay(for: e.executedAt)
            if day != currentDay {
                currentDay = day
                let title: String
                if cal.isDate(day, inSameDayAs: now) { title = "Today" }
                else if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(day, inSameDayAs: y) { title = "Yesterday" }
                else { title = fmt.string(from: day) }
                out.append(ConsoleFolderNode(key: "day:\(Int(day.timeIntervalSince1970))", title: title, kind: .day))
            }
            out[out.count - 1].children.append(HistoryNode(entry: e, connection: id,
                                                           connectionName: showConnection ? names[id] : nil))
        }
        return out
    }

    nonisolated static func groupByFolder(_ queries: [SavedQuery]) -> [NSObject] {
        var byFolder: [String: [SavedQuery]] = [:]
        for q in queries { byFolder[q.folder ?? "", default: []].append(q) }
        func sorted(_ list: [SavedQuery]) -> [NSObject] {
            list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { FavouriteNode(query: $0) }
        }
        var out: [NSObject] = byFolder.keys.filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { name in
                let g = ConsoleFolderNode(key: "folder:\(name)", title: name, kind: .favouriteFolder)
                g.children = sorted(byFolder[name]!)
                return g
            }
        out += sorted(byFolder[""] ?? [])
        return out
    }

    private func apply(_ tree: ConsoleFolderNode, searching: Bool) {
        let selectedKey = (outline.item(atRow: outline.selectedRow) as? ConsoleTreeNode)?.key
        applying = true
        root = tree
        outline.reloadData()
        if searching {
            outline.expandItem(nil, expandChildren: true)
        } else {
            restoreExpansion(nil)
        }
        applying = false
        if let key = selectedKey, let item = find(key) {
            let row = outline.row(forItem: item)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
        }
        let nothing = tree.children.allSatisfy { ($0 as? ConsoleFolderNode)?.children.isEmpty ?? true }
        emptyLabel.isHidden = !(searching && nothing)
        emptyLabel.stringValue = "Nothing matches."
        if outline.selectedRow < 0 { showPreview(nil) }
        if let key = renamingKey { startRename(key) }
    }

    private func restoreExpansion(_ item: Any?) {
        for c in kids(item) {
            guard let node = c as? ConsoleTreeNode, expandable(c), expanded.contains(node.key) else { continue }
            outline.expandItem(c)
            restoreExpansion(c)
        }
    }

    /// The row object with `key`, searching the whole tree.
    func find(_ key: String) -> NSObject? {
        func walk(_ o: NSObject) -> NSObject? {
            if (o as? ConsoleTreeNode)?.key == key { return o }
            for c in kids(o) { if let f = walk(c) { return f } }
            return nil
        }
        return walk(root)
    }

    private func kids(_ o: Any?) -> [NSObject] {
        if o == nil { return [root] }
        if let f = o as? ConsoleFolderNode { return f.children }
        if let c = o as? ConsoleConnectionNode { return c.children }
        return []
    }

    private func expandable(_ o: Any) -> Bool { o is ConsoleFolderNode || ((o as? ConsoleConnectionNode)?.children.isEmpty == false) }

    private func saveExpansion() { QuerySettings.expandedKeys = expanded }

    // MARK: Outline data

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { kids(item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { kids(item)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { expandable(item) }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat { ConsoleTheme.rowHeight }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { ConsoleRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let cell = outlineView.makeView(withIdentifier: ConsoleTreeCell.reuseID, owner: nil) as? ConsoleTreeCell ?? ConsoleTreeCell()
        let phases = workspace?.phases ?? [:]
        cell.configure(item as! NSObject, phase: { phases[$0] })
        cell.nameField.delegate = self
        return cell
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !applying, search.stringValue.isEmpty, let n = notification.userInfo?["NSObject"] as? ConsoleTreeNode else { return }
        expanded.insert(n.key)
        saveExpansion()
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !applying, search.stringValue.isEmpty, let n = notification.userInfo?["NSObject"] as? ConsoleTreeNode else { return }
        expanded.remove(n.key)
        saveExpansion()
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        showPreview(outline.item(atRow: outline.selectedRow) as? NSObject)
    }

    // MARK: Preview

    private var previewOpen = false

    private func setPreviewOpen(_ open: Bool) {
        previewOpen = open
        previewHeight.constant = open ? 130 : 0
        previewScroll.isHidden = !open
        previewBar.isOpen = open
    }

    private func togglePreview() {
        setPreviewOpen(!previewOpen)
        QueryStores.preferences?.set(previewOpen ? "open" : "closed", for: "consoles.preview")
    }

    var isPreviewOpen: Bool { previewOpen }
    var previewText: String { preview.string }

    private func showPreview(_ item: NSObject?) {
        let sql = (item as? ConsoleNode)?.pad.text ?? (item as? FavouriteNode)?.query.sql ?? (item as? HistoryNode)?.entry.sql
        guard let sql else {
            preview.textStorage?.setAttributedString(NSAttributedString(string: "Select a console, favourite or statement.", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor]))
            return
        }
        let text = NSMutableAttributedString(string: sql.isEmpty ? "Empty" : sql, attributes: [
            .font: ConsoleTheme.monoFont(11.5), .foregroundColor: sql.isEmpty ? NSColor.tertiaryLabelColor : NSColor.labelColor])
        func line(_ s: String, _ color: NSColor) {
            text.append(NSAttributedString(string: "\n" + s, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: color]))
        }
        text.append(NSAttributedString(string: "\n"))
        if let p = (item as? ConsoleNode)?.pad {
            if let db = p.database { line("In \(db)", .secondaryLabelColor) }
            line("Edited \(ConsoleTreeCell.relative(p.updatedAt))", .secondaryLabelColor)
        } else if let h = (item as? HistoryNode)?.entry {
            if let db = h.database { line("In \(db)", .secondaryLabelColor) }
            if let err = h.errorMessage { line(err, err == "Cancelled" ? .secondaryLabelColor : .systemRed) }
        } else if let q = (item as? FavouriteNode)?.query {
            line(q.connectionID == nil ? "On every connection" : "This connection only", .secondaryLabelColor)
        }
        preview.textStorage?.setAttributedString(text)
    }

    // MARK: Header buttons

    /// The connection a new console goes to: the selected row's, else the active tab's, else ask.
    private var targetConnection: ConnectionProfile? {
        let item = outline.item(atRow: outline.selectedRow)
        if let c = item as? ConsoleConnectionNode { return c.profile }
        if let c = item as? ConsoleNode { return c.connection }
        return profiles().first { $0.id == connectionID }
    }

    @objc private func newConsoleClicked() {
        if let p = targetConnection { newConsole(for: p); return }
        let menu = NSMenu(title: "New Console for")
        for p in profiles() {
            let item = NSMenuItem(title: p.name, action: #selector(pickConnection(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.id
            item.image = ConsoleTreeCell.dot(Theme.Colors.connection(p.color))
            menu.addItem(item)
        }
        guard let b = headerButtons.first else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.maxY + 4), in: b)
    }

    @objc private func pickConnection(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = profiles().first(where: { $0.id == id }) else { return }
        newConsole(for: p)
    }

    /// Makes `console_N.sql` for `profile` and opens it (connecting first when needed).
    func newConsole(for profile: ConnectionProfile) {
        let open = QueryTabs.openTabs.filter { $0.context.profile.id == profile.id }.map(\.consoleName)
        let database = workspace?.live[profile.id]?.schema.currentDatabase ?? profile.database
        Task {
            let pad = await QueryStores.consoles(for: profile.id).create(database: database, isOpen: true, takenAlso: open)
            expanded.formUnion(["root", "consoles", "conn:\(profile.id.uuidString)"])
            saveExpansion()
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: profile.id)
            onOpenScratchpad?(pad.id, profile.id)
        }
    }

    /// Selects the active tab's console in the tree.
    @objc func locateClicked() {
        let target = activeConsoleProvider?() ?? workspace?.activeQueryTab.map { ($0.scratchpadID, $0.context.profile.id) }
        guard let (id, connection) = target else { NSSound.beep(); return }
        expanded.formUnion(["root", "consoles", "conn:\(connection.uuidString)"])
        saveExpansion()
        if !search.stringValue.isEmpty { search.stringValue = "" }
        reload { [weak self] in self?.select(key: "console:\(id.uuidString)") }
    }

    @objc func expandAllClicked() {
        applying = true
        outline.expandItem(nil, expandChildren: true)
        applying = false
        func walk(_ o: NSObject) {
            if let n = o as? ConsoleTreeNode, expandable(o) { expanded.insert(n.key) }
            kids(o).forEach(walk)
        }
        walk(root)
        saveExpansion()
    }

    @objc func collapseAllClicked() {
        applying = true
        for c in root.children { outline.collapseItem(c, collapseChildren: true) }
        applying = false
        expanded = ["root"]
        saveExpansion()
    }

    @objc private func optionsClicked(_ sender: NSButton) {
        let menu = NSMenu()
        let head = NSMenuItem(title: "History and Favourites", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for (title, all) in [("Active Connection Only", false), ("All Connections", true)] {
            let i = NSMenuItem(title: title, action: #selector(scopeChosen(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = all
            i.state = QuerySettings.treeShowsAllConnections == all ? .on : .off
            i.indentationLevel = 1
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let sortHead = NSMenuItem(title: "Sort Consoles", action: nil, keyEquivalent: "")
        sortHead.isEnabled = false
        menu.addItem(sortHead)
        for (title, recent) in [("By Name", false), ("By Last Edit", true)] {
            let i = NSMenuItem(title: title, action: #selector(sortChosen(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = recent
            i.state = QuerySettings.consolesByRecent == recent ? .on : .off
            i.indentationLevel = 1
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let p = NSMenuItem(title: "Show SQL Preview", action: #selector(previewMenu), keyEquivalent: "")
        p.target = self
        p.state = previewOpen ? .on : .off
        menu.addItem(p)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func scopeChosen(_ sender: NSMenuItem) {
        QuerySettings.treeShowsAllConnections = sender.representedObject as? Bool ?? false
        reload()
    }

    @objc private func sortChosen(_ sender: NSMenuItem) {
        QuerySettings.consolesByRecent = sender.representedObject as? Bool ?? false
        reload()
    }

    @objc private func previewMenu() { togglePreview() }

    @objc private func hideClicked() { workspace?.setPanelOpen(false) }

    // MARK: Activation

    var selectedNode: NSObject? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return outline.item(atRow: row) as? NSObject
    }

    @objc private func doubleClicked() {
        guard outline.clickedRow >= 0, let item = outline.item(atRow: outline.clickedRow) as? NSObject else { return }
        let option = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        activate(item, newTab: option)
    }

    /// Double-click and Return. A console opens (or comes to the front); a connection without consoles gets
    /// `console.sql`; favourites and history insert at the caret (⌥: into a new console).
    func activate(_ item: NSObject, newTab: Bool) {
        switch item {
        case let c as ConsoleNode:
            onOpenScratchpad?(c.pad.id, c.connection.id)
        case let c as ConsoleConnectionNode:
            if c.children.isEmpty { newConsole(for: c.profile) }
            else if outline.isItemExpanded(c) { outline.collapseItem(c) } else { outline.expandItem(c) }
        case let f as FavouriteNode:
            let saved = self.saved
            Task { try? await saved.markUsed(id: f.query.id); Self.postSavedChange() }
            if newTab { onOpenInNewTab?(f.query.sql, f.query) } else { onInsert?(f.query.sql, f.query) }
        case let h as HistoryNode:
            if newTab { onOpenInNewTab?(h.entry.sql, nil) } else { onInsert?(h.entry.sql, nil) }
        case let f as ConsoleFolderNode:
            if outline.isItemExpanded(f) { outline.collapseItem(f) } else { outline.expandItem(f) }
        default: break
        }
    }

    func activateSelection(newTab: Bool) {
        guard let item = outline.item(atRow: outline.selectedRow) as? NSObject else { NSSound.beep(); return }
        activate(item, newTab: newTab)
    }

    static func postSavedChange() {
        NotificationCenter.default.post(name: .dataArmSavedQueriesDidChange, object: nil)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let item = selectedNode else { return }
        func add(_ title: String, _ action: Selector, _ represented: Any? = nil, to m: NSMenu? = nil) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.representedObject = represented
            (m ?? menu).addItem(i)
        }
        switch item {
        case let c as ConsoleNode:
            let text = QueryTabs.tab(for: c.pad.id)?.editor.text ?? c.pad.text
            fillConsoleMenu(menu, ref: ConsoleRef(id: c.pad.id, connection: c.connection), pad: c.pad,
                            favourited: isFavourite(text, connection: c.connection.id))
        case let c as ConsoleConnectionNode:
            fillConnectionMenu(menu, profile: c.profile)
        case is HistoryNode:
            add("Insert", #selector(menuInsert))
            add("Open in New Console", #selector(menuOpenNew))
            add("Copy", #selector(menuCopy))
            menu.addItem(.separator())
            add("Add to Favourites", #selector(menuAddFavourite))
        case let f as FavouriteNode:
            let q = f.query
            add("Insert", #selector(menuInsert))
            add("Open in New Console", #selector(menuOpenNew))
            menu.addItem(.separator())
            add("Rename", #selector(menuRename))
            let move = NSMenuItem(title: "Move to Folder", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            add("No Folder", #selector(menuMove(_:)), "", to: sub)
            sub.items.last?.state = q.folder == nil ? .on : .off
            if !folders.isEmpty { sub.addItem(.separator()) }
            for name in folders {
                add(name, #selector(menuMove(_:)), name, to: sub)
                sub.items.last?.state = q.folder == name ? .on : .off
            }
            sub.addItem(.separator())
            add("New Folder…", #selector(menuNewFolder), to: sub)
            move.submenu = sub
            menu.addItem(move)
            add(q.connectionID == nil ? "This Connection Only" : "Make Global", #selector(menuScope))
            menu.addItem(.separator())
            add("Delete…", #selector(menuDelete))
        default: break
        }
    }

    @objc private func menuOpen() { if let i = selectedNode { activate(i, newTab: false) } }
    @objc private func menuInsert() { if let i = selectedNode { activate(i, newTab: false) } }
    @objc private func menuOpenNew() { if let i = selectedNode { activate(i, newTab: true) } }
    @objc private func menuNewConsole() { if let c = selectedNode as? ConsoleConnectionNode { newConsole(for: c.profile) } }

    @objc private func menuCopy() {
        guard let h = selectedNode as? HistoryNode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(h.entry.sql, forType: .string)
    }

    /// Adds the statement to Favourites (if it is not there yet), shows it and lets the user name it.
    @objc private func menuAddFavourite() {
        guard let h = selectedNode as? HistoryNode else { return }
        let saved = self.saved
        let id = h.connection
        Task {
            if (try? await saved.isSaved(sql: h.entry.sql, connectionID: id)) != true {
                _ = try? await saved.toggle(sql: h.entry.sql, connectionID: id, database: h.entry.database)
            }
            let favs = (try? await saved.queries(for: id)) ?? []
            guard let q = favs.first(where: { Self.sameStatement($0.sql, h.entry.sql) }) else { return }
            expanded.formUnion(["root", "favourites"] + (q.folder.map { ["folder:\($0)"] } ?? []))
            saveExpansion()
            reload { [weak self] in
                self?.select(key: "fav:\(q.id.uuidString)")
                self?.startRename("fav:\(q.id.uuidString)")
            }
            Self.postSavedChange()
        }
    }

    @objc private func menuRename() {
        guard let n = selectedNode as? ConsoleTreeNode else { return }
        startRename(n.key)
    }

    func startRename(_ key: String) {
        guard let item = find(key) else { return }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        renamingKey = key
        outline.selectRowIndexes([row], byExtendingSelection: false)
        (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ConsoleTreeCell)?.beginRename()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let cell = field.superview as? ConsoleTreeCell,
              let item = cell.item else { return }
        renamingKey = nil
        let typed = field.stringValue
        let movement = obj.userInfo?["NSTextMovement"] as? Int
        cell.endRename()
        cell.configure(item, phase: { _ in nil })
        guard movement != NSTextMovement.cancel.rawValue else { return }
        if let c = item as? ConsoleNode {
            guard let name = ConsoleNaming.withSuffix(typed), name != c.pad.title else { return }
            renameConsole(c.pad.id, connection: c.connection.id, to: name)
        } else if let f = item as? FavouriteNode {
            let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != f.query.name else { return }
            let saved = self.saved
            Task {
                try? await saved.rename(id: f.query.id, to: name)
                Self.postSavedChange()
            }
        }
        window?.makeFirstResponder(outline)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)), let cell = control.superview as? ConsoleTreeCell, let item = cell.item {
            renamingKey = nil
            cell.endRename()
            cell.configure(item, phase: { _ in nil })
            window?.makeFirstResponder(outline)
            return true
        }
        return false
    }

    /// `name` must already end in `.sql`. The store may change it (unsafe characters, a name already used).
    func renameConsole(_ id: UUID, connection: UUID, to name: String, then: ((String) -> Void)? = nil) {
        Task {
            let renamed = await QueryStores.consoles(for: connection).update(id) {
                $0.title = name
                $0.renamed = true
            }
            if let renamed { QueryTabs.renamed(id, to: renamed.title); then?(renamed.title) }
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: connection)
        }
    }

    @objc func menuDuplicateConsole(_ sender: Any?) {
        guard let c = selectedNode as? ConsoleNode ?? ((sender as? NSMenuItem)?.representedObject as? ConsoleRef).flatMap({ r in find("console:\(r.id.uuidString)") as? ConsoleNode }) else { return }
        let store = QueryStores.consoles(for: c.connection.id)
        let connection = c.connection.id
        let text = QueryTabs.tab(for: c.pad.id)?.editor.text ?? c.pad.text
        Task {
            let copy = await store.create(text: text, database: c.pad.database, isOpen: false)
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: connection)
            reload { [weak self] in self?.startRename("console:\(copy.id.uuidString)") }
        }
    }

    /// Moves a console to another connection, under a free name there. An open tab closes first. The file and the
    /// history go with it.
    func moveConsole(_ id: UUID, from: UUID, to: UUID, then: ((Scratchpad?) -> Void)? = nil) {
        guard from != to else { then?(nil); return }
        let text = QueryTabs.tab(for: id)?.editor.text
        onDeletedScratchpad?(id)
        Task {
            let source = QueryStores.consoles(for: from)
            guard var pad = await source.get(id) else { then?(nil); return }
            if let text { pad.text = text }
            let target = QueryStores.consoles(for: to)
            let names = await target.names
            if names.contains(where: { $0.lowercased() == pad.title.lowercased() }) || !pad.renamed { pad.title = ConsoleNaming.next(taken: names) }
            pad.isOpen = false
            pad.pinned = false
            pad.order = await target.nextOrder
            let moved = await target.save(pad)
            let history = await source.removeForMove(id: id)
            if let history { await target.adoptHistory(from: history, id: id) }
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: from)
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: to)
            then?(moved)
        }
    }

    /// Whether this text is a Favourite on this connection (or on every connection).
    func isFavourite(_ sql: String, connection: UUID) -> Bool {
        let n = Self.normalised(sql)
        guard !n.isEmpty else { return false }
        return favouriteKeys.contains { ($0.0 == nil || $0.0 == connection) && $0.1 == n }
    }

    nonisolated static func normalised(_ sql: String) -> String {
        sql.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ";"))
    }

    func deleteScratchpad(_ id: UUID, connection: UUID? = nil) {
        QueryTabs.tab(for: id)?.forgetScratchpad()
        onDeletedScratchpad?(id)
        let connection = connection ?? connectionID
        let store = QueryStores.consoles(for: connection)
        Task {
            await store.remove(id: id)
            QueryTabs.noteNames(await store.names, for: connection)
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: connection)
        }
    }

    @objc private func menuMove(_ sender: NSMenuItem) {
        guard let f = selectedNode as? FavouriteNode else { return }
        let folder = sender.representedObject as? String
        let saved = self.saved
        Task {
            try? await saved.move(id: f.query.id, toFolder: folder?.isEmpty == true ? nil : folder)
            Self.postSavedChange()
        }
    }

    @objc private func menuNewFolder() {
        guard let f = selectedNode as? FavouriteNode, let window else { return }
        let alert = NSAlert()
        alert.messageText = "New Folder"
        alert.informativeText = "Move “\(f.query.name)” to a new folder."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
        field.placeholderString = "Folder name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let saved = self.saved
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            Task { @MainActor in
                try? await saved.move(id: f.query.id, toFolder: name)
                Self.postSavedChange()
            }
        }
    }

    @objc private func menuScope() {
        guard var q = (selectedNode as? FavouriteNode)?.query else { return }
        q.connectionID = q.connectionID == nil ? connectionID : nil
        let saved = self.saved
        Task {
            try? await saved.update(q)
            Self.postSavedChange()
        }
    }

    @objc private func menuDelete() {
        guard let q = (selectedNode as? FavouriteNode)?.query, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(q.name)”?"
        alert.informativeText = q.connectionID == nil
            ? "It is removed from Favourites on every connection. This can’t be undone."
            : "This can’t be undone."
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let saved = self.saved
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                try? await saved.delete(id: q.id)
                Self.postSavedChange()
            }
        }
    }

    nonisolated static func sameStatement(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        }
        return norm(a) == norm(b)
    }

    // MARK: For the self-test and screenshots

    func select(key: String) {
        guard let item = find(key) else { return }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    func selectScratchpad(_ id: UUID) { select(key: "console:\(id.uuidString)") }

    /// The rows on screen as text, indented two spaces per level: `"    console.sql [Local Docker]"`.
    var visibleRows: [String] {
        (0..<outline.numberOfRows).compactMap { row in
            guard let item = outline.item(atRow: row) as? NSObject else { return nil }
            return String(repeating: "  ", count: outline.level(forRow: row)) + ConsoleTreeCell.plainTitle(item)
        }
    }

    func isExpanded(_ key: String) -> Bool { find(key).map { outline.isItemExpanded($0) } ?? false }

    var shownScratchpadTitles: [String] {
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? ConsoleNode)?.pad.title }
    }
}

// MARK: - Tree items

protocol ConsoleTreeNode: AnyObject { var key: String { get } }

final class ConsoleFolderNode: NSObject, ConsoleTreeNode {
    enum Kind { case root, consoles, favourites, history, favouriteFolder, day }
    let key: String
    let title: String
    let kind: Kind
    var children: [NSObject] = []
    init(key: String, title: String, kind: Kind) {
        self.key = key
        self.title = title
        self.kind = kind
    }
    func child(_ key: String) -> ConsoleFolderNode? { children.first { ($0 as? ConsoleTreeNode)?.key == key } as? ConsoleFolderNode }
}

final class ConsoleConnectionNode: NSObject, ConsoleTreeNode {
    let profile: ConnectionProfile
    var children: [NSObject] = []
    var key: String { "conn:\(profile.id.uuidString)" }
    init(profile: ConnectionProfile) { self.profile = profile }
}

final class ConsoleNode: NSObject, ConsoleTreeNode {
    let pad: Scratchpad
    let connection: ConnectionProfile
    let isOpen: Bool
    var key: String { "console:\(pad.id.uuidString)" }
    init(pad: Scratchpad, connection: ConnectionProfile, isOpen: Bool) {
        self.pad = pad
        self.connection = connection
        self.isOpen = isOpen
    }
}

final class FavouriteNode: NSObject, ConsoleTreeNode {
    let query: SavedQuery
    var key: String { "fav:\(query.id.uuidString)" }
    init(query: SavedQuery) { self.query = query }
}

final class HistoryNode: NSObject, ConsoleTreeNode {
    let entry: HistoryEntry
    let connection: UUID
    let connectionName: String?
    var key: String { "hist:\(entry.id.uuidString)" }
    init(entry: HistoryEntry, connection: UUID, connectionName: String?) {
        self.entry = entry
        self.connection = connection
        self.connectionName = connectionName
    }
}

// MARK: - Views

/// Return opens; ⌥Return opens favourites and history in a new console.
final class ConsoleOutlineView: NSOutlineView {
    weak var panel: QuerySidePanel?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            let option = event.modifierFlags.contains(.option)
            MainActor.assumeIsolated { panel?.activateSelection(newTab: option) }
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let handled: Bool = MainActor.assumeIsolated { panel?.handleConsoleKey(keyCode: event.keyCode, flags: flags, key: key) ?? false }
        if handled { return }
        super.keyDown(with: event)
    }
}

/// The selection pill the left tree uses.
final class ConsoleRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: ConsoleTheme.pillInset, dy: 1)
        (isEmphasized ? ConsoleTheme.selectionFocused : ShellTheme.Colors.rowSelected).setFill()
        NSBezierPath(roundedRect: r, xRadius: ConsoleTheme.pillRadius, yRadius: ConsoleTheme.pillRadius).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// "SQL Preview" bar over the preview pane; click to show or hide it.
final class PreviewHeaderView: NSView {
    var onToggle: (() -> Void)?
    var isOpen = false { didSet { update() } }
    private let button = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(toggle)
        let line = HairlineView()
        for v in [button, line] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: topAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func update() {
        button.image = ShellTheme.symbol(isOpen ? "chevron.down" : "chevron.right", size: 9, weight: .semibold, description: "")
        button.contentTintColor = .secondaryLabelColor
        button.attributedTitle = NSAttributedString(string: " SQL Preview", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor])
        button.setAccessibilityLabel(isOpen ? "Hide SQL preview" : "Show SQL preview")
    }

    @objc private func toggle() { onToggle?() }
}

/// One row: icon, name, a dim part (`[Local Docker]`, a time), and a dot for consoles open in a tab.
final class ConsoleTreeCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("console.tree")
    let nameField = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let openDot = NSImageView()
    private let trailing = NSTextField(labelWithString: "")
    private(set) var item: NSObject?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.reuseID
        icon.imageScaling = .scaleNone
        nameField.lineBreakMode = .byTruncatingTail
        nameField.maximumNumberOfLines = 1
        nameField.usesSingleLineMode = true
        nameField.cell?.wraps = false
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trailing.font = .systemFont(ofSize: 11)
        trailing.textColor = .tertiaryLabelColor
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        openDot.imageScaling = .scaleNone
        for v in [icon, nameField, trailing, openDot] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        textField = nameField
        imageView = icon
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -4),
            trailing.trailingAnchor.constraint(equalTo: openDot.leadingAnchor, constant: -2),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            openDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            openDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            openDot.widthAnchor.constraint(equalToConstant: 8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    static func dot(_ color: NSColor, size: CGFloat = 9) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        img.accessibilityDescription = "Connection colour"
        return img
    }

    /// What the row reads as, for tests: `console.sql [Local Docker]`.
    static func plainTitle(_ item: NSObject) -> String {
        switch item {
        case let f as ConsoleFolderNode: return f.title
        case let c as ConsoleConnectionNode: return c.profile.name
        case let c as ConsoleNode: return ConsoleNaming.tabTitle(c.pad.title, connection: c.connection.name)
        case let f as FavouriteNode: return f.query.name
        case let h as HistoryNode: return firstLine(h.entry.sql)
        default: return ""
        }
    }

    @MainActor
    func configure(_ item: NSObject, phase: (UUID) -> ConnectionPhase?) {
        self.item = item
        endRename()
        let font = ConsoleTheme.rowFont
        // The bracket part is smaller and dim, as in DataGrip: `console.sql [Local Docker]`.
        let dim: [NSAttributedString.Key: Any] = [.font: font.withSize(font.pointSize - 1.5), .foregroundColor: NSColor.secondaryLabelColor]
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        trailing.stringValue = ""
        openDot.image = nil
        openDot.toolTip = nil
        toolTip = nil
        icon.contentTintColor = ConsoleTheme.iconTint
        switch item {
        case let f as ConsoleFolderNode:
            let symbol: String
            switch f.kind {
            case .root: symbol = "tray.full"
            case .favourites: symbol = "star"
            case .history: symbol = "clock.arrow.circlepath"
            case .day: symbol = "calendar"
            default: symbol = "folder"
            }
            icon.image = ShellTheme.symbol(symbol, size: ConsoleTheme.rowIconSize, description: f.title)
            nameField.attributedStringValue = NSAttributedString(string: f.title, attributes: plain)
            if f.kind == .day || f.kind == .favouriteFolder { trailing.stringValue = "\(f.children.count)" }
            setAccessibilityLabel(f.title)
        case let c as ConsoleConnectionNode:
            icon.image = Self.dot(Theme.Colors.connection(c.profile.color))
            icon.contentTintColor = nil
            nameField.attributedStringValue = NSAttributedString(string: c.profile.name, attributes: plain)
            switch phase(c.profile.id) {
            case .connecting?, .reconnecting?:
                openDot.image = Self.dot(ShellTheme.Colors.reconnecting, size: 6)
                openDot.toolTip = "Connecting"
            default: break
            }
            toolTip = c.children.isEmpty ? "No consoles yet. Double-click to make console.sql." : nil
            setAccessibilityLabel(c.profile.name)
        case let c as ConsoleNode:
            icon.image = ShellTheme.symbol("terminal", size: ConsoleTheme.rowIconSize - 1, description: "Console")
            let s = NSMutableAttributedString(string: c.pad.title, attributes: plain)
            s.append(NSAttributedString(string: " [\(c.connection.name)]", attributes: dim))
            // The first line is the dim preview: on hover here, and in the SQL Preview pane.
            let first = Self.firstLine(c.pad.text)
            nameField.attributedStringValue = s
            if c.isOpen {
                openDot.image = Self.dot(.controlAccentColor, size: 6)
                openDot.toolTip = "Open in a tab"
            }
            toolTip = first.isEmpty ? "Empty" : first
            if c.pad.pinned, let pin = ShellTheme.symbol("pin.fill", size: 9, description: "Pinned") {
                let att = NSTextAttachment()
                att.image = pin.withSymbolConfiguration(.init(paletteColors: [.tertiaryLabelColor]))
                trailing.attributedStringValue = NSAttributedString(attachment: att)
            }
            setAccessibilityLabel(c.pad.title + (c.isOpen ? ", open" : "") + (c.pad.pinned ? ", pinned" : ""))
        case let f as FavouriteNode:
            icon.image = ShellTheme.symbol(f.query.connectionID == nil ? "globe" : "star", size: ConsoleTheme.rowIconSize - 1,
                                           description: f.query.connectionID == nil ? "On every connection" : "Favourite")
            nameField.attributedStringValue = NSAttributedString(string: f.query.name, attributes: plain)
            toolTip = f.query.sql
            setAccessibilityLabel(f.query.name)
        case let h as HistoryNode:
            let failed = h.entry.failed && h.entry.errorMessage != "Cancelled"
            icon.image = ShellTheme.symbol(failed ? "xmark.circle" : "text.alignleft", size: ConsoleTheme.rowIconSize - 2,
                                           description: failed ? "Failed" : "Ran")
            icon.contentTintColor = failed ? .systemRed : ConsoleTheme.iconTint
            let s = NSMutableAttributedString(string: Self.firstLine(h.entry.sql), attributes: [
                .font: ConsoleTheme.monoFont(12), .foregroundColor: failed ? NSColor.secondaryLabelColor : NSColor.labelColor])
            if let n = h.connectionName { s.append(NSAttributedString(string: " [\(n)]", attributes: dim)) }
            nameField.attributedStringValue = s
            trailing.stringValue = Self.timeFormat.string(from: h.entry.executedAt)
            var tip = [QueryFormat.duration(seconds: h.entry.duration)]
            if let n = h.entry.rowCount { tip.append(QueryFormat.rows(n)) }
            if let e = h.entry.errorMessage { tip.append(e) }
            if let src = h.entry.source { tip.append(src) }
            toolTip = tip.joined(separator: " · ")
            setAccessibilityLabel(Self.firstLine(h.entry.sql))
        default: break
        }
        // One line, cut at the end; a long first statement must never wrap into the next row.
        let m = NSMutableAttributedString(attributedString: nameField.attributedStringValue)
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail
        m.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: m.length))
        nameField.attributedStringValue = m
    }

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let relativeFormat: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    /// "now", "5 min. ago", "2 days ago".
    static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return "now" }
        return relativeFormat.localizedString(for: date, relativeTo: now)
    }

    static func firstLine(_ sql: String) -> String {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        return line.count > 300 ? String(line.prefix(300)) : line
    }

    /// Edits the name in place; for a console only the part before `.sql` is selected.
    @MainActor
    func beginRename() {
        let name: String
        switch item {
        case let c as ConsoleNode: name = c.pad.title
        case let f as FavouriteNode: name = f.query.name
        default: return
        }
        nameField.stringValue = name
        nameField.font = ConsoleTheme.rowFont
        nameField.isEditable = true
        nameField.isBordered = true
        nameField.drawsBackground = true
        nameField.backgroundColor = .textBackgroundColor
        nameField.isSelectable = true
        window?.makeFirstResponder(nameField)
        let stem = item is ConsoleNode ? (ConsoleNaming.stem(name) as NSString).length : (name as NSString).length
        nameField.currentEditor()?.selectedRange = NSRange(location: 0, length: stem)
    }

    @MainActor
    func endRename() {
        nameField.isEditable = false
        nameField.isBordered = false
        nameField.drawsBackground = false
    }
}

/// Old name of the row helpers; the Output log still calls them.
enum PanelEntryCell {
    static func firstLine(_ sql: String) -> String { ConsoleTreeCell.firstLine(sql) }
    static func relative(_ date: Date) -> String { ConsoleTreeCell.relative(date) }
}
