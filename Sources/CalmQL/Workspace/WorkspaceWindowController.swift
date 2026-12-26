import AppKit
import CalmQLCore

@MainActor
private final class TabRecord {
    enum Kind { case table, structure, console, tool }

    let id = UUID()
    let content: WorkspaceTabContent
    /// Same key = same thing; used to focus a table that is already open.
    let key: String?
    /// The connection the tab belongs to.
    let connection: UUID
    let kind: Kind
    /// The table a table or structure tab shows (for its title and the breadcrumb).
    let table: TableSummary?
    init(content: WorkspaceTabContent, key: String?, connection: UUID, kind: Kind, table: TableSummary? = nil) {
        self.content = content
        self.key = key
        self.connection = connection
        self.kind = kind
        self.table = table
    }
}

/// The backdrop under the islands, with the header row on top and the breadcrumb row at the bottom.
@MainActor
private final class WorkspaceRootViewController: NSViewController {
    let split: NSSplitViewController
    let header = HeaderBarView()
    let statusBar = StatusBarView()
    var onLayout: (() -> Void)?
    /// The Services island: full width, between the three islands and the breadcrumb row.
    let servicesHost = IslandView()
    let servicesHandle = ServicesResizeHandle()
    var servicesHeight: NSLayoutConstraint!

    init(split: NSSplitViewController) {
        self.split = split
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = BackdropView()
        view = root
        addChild(split)
        let m = ShellTheme.Metrics.self
        for v in [header, split.view, servicesHost, servicesHandle, statusBar] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        servicesHeight = servicesHost.heightAnchor.constraint(equalToConstant: 0)
        servicesHost.isHidden = true
        servicesHandle.isHidden = true
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: m.headerHeight),
            split.view.topAnchor.constraint(equalTo: header.bottomAnchor),
            split.view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m.windowMargin),
            split.view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m.windowMargin),
            split.view.bottomAnchor.constraint(equalTo: servicesHost.topAnchor, constant: -m.windowMargin / 2),
            servicesHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m.windowMargin),
            servicesHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m.windowMargin),
            servicesHost.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            servicesHeight,
            servicesHandle.leadingAnchor.constraint(equalTo: servicesHost.leadingAnchor),
            servicesHandle.trailingAnchor.constraint(equalTo: servicesHost.trailingAnchor),
            servicesHandle.centerYAnchor.constraint(equalTo: servicesHost.topAnchor, constant: -m.windowMargin / 4),
            servicesHandle.heightAnchor.constraint(equalToConstant: 8),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        onLayout?()
    }
}

/// The window's ground: the backdrop colour the islands sit on.
private final class BackdropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = ShellTheme.Colors.backdrop.cgColor }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateLayer() }
    override var mouseDownCanMoveWindow: Bool { true }
}

/// The one main window: every saved connection on the left, tabs of any connection in the middle,
/// consoles on the right, each in its own island. The chrome (colour strip, header, pills, breadcrumb, status)
/// follows the active tab's connection.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation,
    SidebarDelegate, TabBarDelegate {

    private(set) var live: [UUID: LiveConnection] = [:]
    private(set) var phases: [UUID: ConnectionPhase] = [:]
    /// Connections opened by the test launch flags; they are not saved in the store.
    var extraProfiles: [ConnectionProfile] = []
    var storeProfiles: [ConnectionProfile] = []
    /// Reconnects per connection since it was connected (Diagnostics).
    var reconnectCounts: [UUID: Int] = [:]
    /// Off in tests: they must never show a sheet.
    var showsReconnectSheet = true
    /// The documentation popover on screen, if any.
    var docPopover: NSPopover?

    private let sidebar = SidebarViewController()
    private let content = WorkspaceContentViewController()
    private let split = NSSplitViewController()
    private let root: WorkspaceRootViewController
    /// The right island: consoles (the console agent's view), favourites, history.
    private let panel: QuerySidePanel
    private let panelItem: NSSplitViewItem
    private let sidebarItem: NSSplitViewItem
    let services = ServicesModel()
    private var servicesPanel: ServicesPanelView?
    /// Source id of a table tab's connection -> its tab.
    private var sourceTab: [UUID: UUID] = [:]
    private var servicesHeightValue: CGFloat {
        get { CGFloat(AppServices.shared?.preferences.string("services.height").flatMap(Double.init) ?? 260) }
        set { AppServices.shared?.preferences.set(String(Double(newValue)), for: "services.height") }
    }
    private var servicesOpen: Bool { !root.servicesHost.isHidden }

    private var tabs: [TabRecord] = []
    private var selectedID: UUID?
    /// The tab each connection showed last, for jumping to a connection from the switcher.
    private var lastTab: [UUID: UUID] = [:]
    private var closingTabs: Set<UUID> = []
    private var recentTables: [String] = []
    private var palette: OpenTablePalette?
    private var exportPalette: OpenTablePalette?
    private var settings: NSPopover?
    private var isClosingWindow = false
    private var closeApproved = false
    private var observers: [NSObjectProtocol] = []
    /// The connection the chrome shows when no tab is open.
    private var treeConnection: UUID?
    private var shownConnection: UUID?

    private var header: HeaderBarView { root.header }
    private var statusBar: StatusBarView { root.statusBar }

    init() {
        panel = QuerySidePanel(connectionID: UUID(), history: nil, saved: QueryStores.savedQueries, scratchpads: nil)
        let panelController = NSViewController()
        panelController.view = panel

        split.splitView = IslandSplitView()
        sidebarItem = NSSplitViewItem(viewController: IslandController(sidebar))
        sidebarItem.minimumThickness = ShellTheme.Metrics.sidebarMinWidth
        sidebarItem.maximumThickness = ShellTheme.Metrics.sidebarMaxWidth
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = .init(260)
        let contentItem = NSSplitViewItem(viewController: IslandController(content))
        contentItem.minimumThickness = Self.contentMin
        panelItem = NSSplitViewItem(viewController: IslandController(panelController))
        panelItem.minimumThickness = Self.panelMin
        panelItem.maximumThickness = Self.panelMax
        panelItem.canCollapse = true
        panelItem.holdingPriority = .init(255)
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.addSplitViewItem(panelItem)
        // Widths are kept in the app's preferences (clamped on the way back), not by AppKit's autosave, which
        // could bring back a stale, very wide sidebar.
        split.splitView.isVertical = true
        root = WorkspaceRootViewController(split: split)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)

        window.contentViewController = root
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.minSize = NSSize(width: 560, height: 420)
        window.title = "CalmQL"
        // No toolbar: the header row is ours, under a transparent title bar (clicks pass through to it).
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        applyToolbar(true)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed

        let name = "CalmQL.MainWindow"
        if !window.setFrameUsingName(name) { window.center() }
        window.setFrameAutosaveName(name)

        content.tabBar.delegate = self
        content.tabBar.contextMenuExtras = { [weak self] id in self?.consoleTabMenu(forTab: id).map { [$0] } ?? [] }
        sidebar.delegate = self
        content.loadViewIfNeeded()
        content.show(nil)
        content.tabBar.reload(items: [], selected: nil)
        groupTabs = AppServices.shared?.preferences.string("workspace.groupTabs") != "off"
        wireHeader()
        wirePanel()
        wireServices()
        (split.splitView as? IslandSplitView)?.onResetWidths = { [weak self] in self?.resetWidths() }
        root.onLayout = { [weak self] in self?.layoutTrafficLights() }
        statusBar.onSelectPath = { [weak self] path in self?.revealInTree(path) }
        restoreWidths()
        updateChrome(animated: false)
        Task { await loadProfiles() }
        // The welcome window adds, edits, imports and deletes connections too.
        NotificationCenter.default.addObserver(forName: ConnectionStore.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.loadProfiles() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func present() {
        showWindow(nil)
        if !(AppServices.shared?.options.screenshotMode ?? false) && !CalmQLApp.isScreenshotRun {
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFront(nil)
        }
        layoutTrafficLights()
    }

    // MARK: Title bar

    /// Tells the header how much room the traffic lights take. (An empty compact toolbar makes the title bar tall
    /// enough that the system centres the lights on our header row; moving them by hand does not survive AppKit's
    /// own title-bar layout.)
    func layoutTrafficLights() {
        guard let window else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard !window.styleMask.contains(.fullScreen), !fakeFullScreen, let titlebar = buttons.first?.superview else {
            header.leadingInset = 12
            return
        }
        let right = buttons.map { titlebar.convert($0.frame, to: nil).maxX }.max() ?? 70
        header.leadingInset = (right + 14).rounded()
    }

    func windowDidResize(_ notification: Notification) {
        layoutTrafficLights()
        unfoldIfRoom()
    }
    /// The empty toolbar only exists to make the title bar tall enough to centre the traffic lights. In full
    /// screen AppKit moves a toolbar into its own opaque bar above the content, which hid the whole header row
    /// (and the PRODUCTION pill). Without a toolbar the content runs to the top edge and the header stays visible.
    private(set) var fakeFullScreen = false
    private func applyToolbar(_ on: Bool) {
        guard let window else { return }
        if on {
            if window.toolbar == nil { window.toolbar = NSToolbar(identifier: "CalmQL.MainWindow") }
            window.toolbarStyle = .unifiedCompact
        } else {
            window.toolbar = nil
        }
    }
    func windowWillEnterFullScreen(_ notification: Notification) { applyToolbar(false) }
    func windowDidEnterFullScreen(_ notification: Notification) { layoutTrafficLights() }
    func windowWillExitFullScreen(_ notification: Notification) { applyToolbar(true) }
    func windowDidExitFullScreen(_ notification: Notification) { layoutTrafficLights() }
    /// Debug: the same state changes the window makes on entering full screen, without switching Spaces.
    func debugSimulateFullScreen() {
        fakeFullScreen = true
        applyToolbar(false)
        layoutTrafficLights()
        window?.contentView?.layoutSubtreeIfNeeded()
    }
    func windowDidBecomeKey(_ notification: Notification) { layoutTrafficLights() }
    func windowDidResignKey(_ notification: Notification) { layoutTrafficLights() }

    private func wireHeader() {
        header.switcher.onClick = { [weak self] b in self?.showSwitcherMenu(from: b) }
        header.servicesButton.target = self
        header.servicesButton.action = #selector(toggleServices(_:))
        header.explorerButton.target = self
        header.explorerButton.action = #selector(toggleSidebar(_:))
        header.consolesButton.target = self
        header.consolesButton.action = #selector(toggleScratchpads(_:))
        header.processButton.target = self
        header.processButton.action = #selector(openProcessList(_:))
        header.metricsButton.target = self
        header.metricsButton.action = #selector(openMetricsBoard(_:))
        header.moreButton.target = self
        header.moreButton.action = #selector(showMoreMenu(_:))
        header.searchButton.target = self
        header.searchButton.action = #selector(openTable(_:))
        header.settingsButton.target = self
        header.settingsButton.action = #selector(showSettings(_:))
    }

    /// The menu built last by the switcher, for the self-test and screenshots.
    private(set) var lastSwitcherMenu: NSMenu?

    func switcherMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func title(_ t: String) {
            let h = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
        }
        let active = activeConnectionID
        let connected = connectedConnections.map(\.profile)
        // Connected first, then the rest the tree shows (the environment filter applies).
        let others = sidebar.profiles.filter { p in live[p.id] == nil && (sidebar.envFilter == nil || p.environment == sidebar.envFilter) }
        if !connected.isEmpty {
            title("Connected")
            for p in connected { menu.addItem(connectionItem(p, active: p.id == active)) }
        }
        if !others.isEmpty {
            if !connected.isEmpty { menu.addItem(.separator()) }
            title("Connections")
            for p in others.prefix(15) { menu.addItem(connectionItem(p, active: p.id == active)) }
        }
        menu.addItem(.separator())
        let env = NSMenuItem(title: "Environment", action: nil, keyEquivalent: "")
        let envMenu = NSMenu()
        let choices: [(String, ConnectionEnvironment?)] = [("All", nil), ("Local", .local), ("Dev", .development),
                                                           ("Staging", .staging), ("Production", .production)]
        for (t, e) in choices {
            let mi = NSMenuItem(title: t, action: #selector(pickEnvironment(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = e?.rawValue ?? "all"
            mi.state = sidebar.envFilter == e ? .on : .off
            envMenu.addItem(mi)
        }
        env.submenu = envMenu
        menu.addItem(env)
        menu.addItem(.separator())
        let new = NSMenuItem(title: "New Connection…", action: #selector(newConnection(_:)), keyEquivalent: "n")
        new.target = self
        menu.addItem(new)
        let welcome = NSMenuItem(title: "Welcome Window", action: #selector(CalmQLAppCommands.showWelcome(_:)), keyEquivalent: "0")
        welcome.keyEquivalentModifierMask = [.command, .shift]
        welcome.target = NSApp.delegate
        menu.addItem(welcome)
        lastSwitcherMenu = menu
        return menu
    }

    /// The menu as text, one line per item, two spaces per level, for the self-test.
    static func outline(of menu: NSMenu, level: Int = 0) -> [String] {
        menu.items.flatMap { item -> [String] in
            let line = String(repeating: "  ", count: level) + (item.isSeparatorItem ? "—" : item.title)
            return [line] + (item.submenu.map { outline(of: $0, level: level + 1) } ?? [])
        }
    }

    private func connectionItem(_ p: ConnectionProfile, active: Bool) -> NSMenuItem {
        let mi = NSMenuItem(title: p.name, action: #selector(jumpToConnection(_:)), keyEquivalent: "")
        mi.target = self
        mi.representedObject = p.id
        mi.state = active ? .on : .off
        mi.image = Self.dot(Theme.Colors.connection(p.color), hollow: live[p.id] == nil)
        if p.environment == .production { mi.toolTip = "Production" }
        return mi
    }

    private static func dot(_ color: NSColor, hollow: Bool) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
            let path = NSBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5))
            if hollow { color.setStroke(); path.lineWidth = 1.2; path.stroke() } else { color.setFill(); path.fill() }
            return true
        }
    }

    private func showSwitcherMenu(from button: NSView) {
        switcherMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 6), in: button)
    }

    /// The switcher: show the connection's last tab, or, with none, select it in the tree.
    @objc private func jumpToConnection(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        jump(to: id)
    }

    func jump(to id: UUID) {
        if let t = lastTab[id], tabs.contains(where: { $0.id == t }) {
            select(t)
        } else if let r = tabs.last(where: { $0.connection == id }) {
            select(r.id)
        } else {
            treeConnection = id
            if selectedID != nil { selectedID = nil; content.show(nil); refreshTabBar() }
            updateChrome(animated: true)
        }
        if sidebarItem.isCollapsed { toggleSidebar(nil) }
        sidebar.reveal(connection: id, expand: false)
    }

    @objc private func pickEnvironment(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String
        sidebar.setEnvironmentFilter(raw.flatMap(ConnectionEnvironment.init(rawValue:)))
    }

    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
            mi.keyEquivalentModifierMask = mods
            mi.target = self
            menu.addItem(mi)
        }
        add("New Console", #selector(newQueryTab(_:)), "t")
        add("Open Table…", #selector(openTable(_:)), "p")
        add("Export Table…", #selector(exportTable(_:)))
        menu.addItem(.separator())
        add("Show History", #selector(showHistory(_:)), "h", [.command, .control])
        add("Reload Databases", #selector(reloadSchema(_:)))
        menu.addItem(.separator())
        add("Reconnect", #selector(reconnect(_:)))
        add("Disconnect", #selector(disconnect(_:)), "d", [.command, .shift])
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 6), in: sender)
    }

    @objc func showSettings(_ sender: Any?) {
        if let settings, settings.isShown { settings.close(); return }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = SettingsViewController()
        settings = p
        p.show(relativeTo: header.settingsButton.bounds, of: header.settingsButton, preferredEdge: .minY)
    }

    // MARK: Profiles

    func loadProfiles() async {
        guard let services = AppServices.shared else { return }
        _ = try? await services.store.load()
        storeProfiles = await services.store.profiles
        pushProfiles()
    }

    func pushProfiles() {
        let saved = Set(storeProfiles.map(\.id))
        sidebar.setProfiles(storeProfiles + extraProfiles.filter { !saved.contains($0.id) })
        for (id, l) in live { sidebar.setPhase(phases[id] ?? .connected, for: id, live: l) }
        for (id, p) in phases where live[id] == nil && p != .disconnected { sidebar.setPhase(p, for: id) }
        updateChrome(animated: false)
    }

    func profile(_ id: UUID) -> ConnectionProfile? {
        live[id]?.profile ?? storeProfiles.first { $0.id == id } ?? extraProfiles.first { $0.id == id }
    }

    // MARK: Connecting

    /// Connects `profile` (asking about write access on production first), then shows its databases.
    func connect(_ profile: ConnectionProfile, askProduction: Bool = true) {
        guard live[profile.id] == nil, phases[profile.id] != .connecting else { return }
        if askProduction, profile.environment == .production, !profile.readOnly, let window {
            ProductionWriteConfirm.ask(for: profile, on: window) { [weak self] answer in
                switch answer {
                case .readOnly: Task { try? await self?.connectNow(profile, forceReadOnly: true) }
                case .write: Task { try? await self?.connectNow(profile, forceReadOnly: false) }
                case .cancel: break
                }
            }
            return
        }
        Task { try? await connectNow(profile, forceReadOnly: false) }
    }

    /// Opens a session for `profile`. Throws the error after showing it on the connection's row.
    func connectNow(_ original: ConnectionProfile, forceReadOnly: Bool) async throws {
        var p = original
        if forceReadOnly { p.readOnly = true }
        if live[p.id] != nil { sidebar.reveal(connection: p.id); return }
        setPhase(.connecting, for: p.id)
        do {
            let l = try await LiveConnection.open(p, secrets: AppServices.shared.secrets, imported: AppServices.shared.importedPasswords)
            // "Open Read-Only" is a choice for this session: the saved profile still says write access.
            if forceReadOnly && !original.readOnly {
                l.forcedReadOnly = true
                l.context.writeAfterReconnect = true
            }
            adopt(l)
        } catch {
            setPhase(.failed(error.calmqlMessage), for: p.id)
            throw error
        }
    }

    /// Takes over an open session (the welcome window and the test flags open them themselves).
    func adopt(_ l: LiveConnection) {
        if let old = live[l.id], old.session !== l.session { Task { await old.session.close() } }
        if storeProfiles.first(where: { $0.id == l.id }) == nil, extraProfiles.first(where: { $0.id == l.id }) == nil {
            extraProfiles.append(l.profile)
            pushProfiles()
        }
        live[l.id] = l
        services.attach(connection: l.id, name: l.profile.name, session: l.session)
        wireContext(l.context, id: l.id)
        observeSchema(l)
        setPhase(.connected, for: l.id)
        Task { await l.schema.start() }
        startHealthChecks(l)
        QueryTabs.restoreScratchpads(context: l.context)
        treeConnection = l.id
        sidebar.reveal(connection: l.id)
        updateChrome(animated: true)
        panel.connectionsChanged()
    }

    private func setPhase(_ p: ConnectionPhase, for id: UUID) {
        phases[id] = p
        sidebar.setPhase(p, for: id, live: live[id])
        NotificationCenter.default.post(name: .calmqlConnectionPhaseDidChange, object: id)
        if id == activeConnectionID { updateChrome(animated: false) }
    }

    /// Closes the connection's tabs (asking each, as ⌘W does), then its session.
    @discardableResult
    func disconnect(_ id: UUID) async -> Bool {
        guard let l = live[id] else { return true }
        for r in tabs where r.connection == id {
            if !(await r.content.tabWillClose()) { return false }
        }
        for r in tabs.filter({ $0.connection == id }) { removeTab(r, askedAlready: true) }
        l.health?.cancel()
        live[id] = nil
        services.detach(connection: id)
        await l.session.close()
        setPhase(.disconnected, for: id)
        panel.connectionsChanged()
        updateChrome(animated: true)
        return true
    }

    /// The connections that are connected now, for the palette, the console picker and the right sidebar.
    var connectedConnections: [LiveConnection] {
        let ids = sidebar.profiles.map(\.id)
        return ids.compactMap { live[$0] }
    }

    // MARK: Active connection

    /// The selected tab's connection, else the one selected in the tree.
    var activeConnectionID: UUID? {
        if let r = tabs.first(where: { $0.id == selectedID }) { return r.connection }
        return treeConnection
    }

    var activeConnection: LiveConnection? { activeConnectionID.flatMap { live[$0] } }

    /// For callers written before there were several connections (tools' debug flags).
    var session: Session { activeConnection?.session ?? connectedConnections.first!.session }
    var profile: ConnectionProfile { activeConnection?.profile ?? connectedConnections.first!.profile }

    /// Strip, header, pills, breadcrumb and status follow the active connection.
    func updateChrome(animated: Bool) {
        let id = activeConnectionID
        let p = id.flatMap { profile($0) }
        let l = id.flatMap { live[$0] }
        let color = p.map { Theme.Colors.connection($0.color) }
        content.strip.setColor(color ?? .clear, animated: animated && shownConnection != id)
        shownConnection = id
        window?.title = p?.name ?? "CalmQL"
        if let p, let l {
            window?.subtitle = "\(p.user)@\(p.host) · MySQL \(l.serverVersion)"
        } else if let p {
            window?.subtitle = "\(p.user)@\(p.host) · not connected"
        } else {
            window?.subtitle = live.isEmpty ? "No connection open" : ""
        }
        header.switcher.configure(name: p?.name, color: color)
        header.switcher.toolTip = window?.subtitle
        header.setTint(color ?? .clear)
        header.setBadges(p?.badges(solid: true) ?? [])
        header.explorerButton.isOn = !sidebarItem.isCollapsed
        header.consolesButton.isOn = !panelItem.isCollapsed
        header.servicesButton.isOn = servicesOpen
        let anyLive = !live.isEmpty
        for b in [header.processButton, header.metricsButton] { b.isEnabled = anyLive }
        content.setEmptyHint(anyConnected: anyLive)
        statusBar.setDatabase(l?.schema.currentDatabase)
        statusBar.setReadOnly(l?.profile.readOnly ?? p?.readOnly ?? false)
        switch id.flatMap({ phases[$0] }) {
        case .connected?: statusBar.setConnectionState(.connected)
        case .reconnecting?, .connecting?: statusBar.setConnectionState(.reconnecting)
        case .lost?, .failed?: statusBar.setConnectionState(.lost)
        default: statusBar.setConnectionState(l == nil ? .disconnected : .connected)
        }
        updateBreadcrumb()
        if let id, live[id] != nil { panel.setActiveConnection(id) }
    }

    // MARK: Breadcrumb

    private func updateBreadcrumb() {
        statusBar.setPath(breadcrumb())
    }

    /// `Database › Connection › database › tables › ▦ table` for the active tab, else for the tree selection.
    func breadcrumb() -> [BreadcrumbSegment] {
        var out = [BreadcrumbSegment(title: "Database", path: .root)]
        if let r = tabs.first(where: { $0.id == selectedID }) {
            guard let p = profile(r.connection) else { return out }
            out.append(BreadcrumbSegment(title: p.name, path: .connection(r.connection)))
            switch r.kind {
            case .table, .structure:
                guard let t = r.table else { break }
                let kind: SidebarSection.Kind = t.kind == .view ? .views : .tables
                out.append(BreadcrumbSegment(title: t.database, path: .database(r.connection, t.database)))
                out.append(BreadcrumbSegment(title: kind.title, path: .folder(r.connection, t.database, kind)))
                out.append(BreadcrumbSegment(title: t.name, symbol: kind.symbol, path: .object(r.connection, t.database, t.name)))
            case .console:
                if let db = (r.content as? QueryTab)?.runner.database ?? live[r.connection]?.schema.currentDatabase {
                    out.append(BreadcrumbSegment(title: db, path: .database(r.connection, db)))
                }
            case .tool:
                break
            }
            return out
        }
        return out + sidebar.selectedBreadcrumb()
    }

    /// A breadcrumb step was clicked: show that node in the tree.
    func revealInTree(_ path: TreePath) {
        if sidebarItem.isCollapsed { toggleSidebar(nil) }
        sidebar.reveal(path)
        sidebar.focusList()
    }

    // MARK: Wiring

    private func wireContext(_ c: WorkspaceContext, id: UUID) {
        c.statusHandler = { [weak self] text in self?.statusBar.setMessage(text) }
        c.summaryHandler = { [weak self, weak c] agg, pos in
            self?.statusBar.setSelectionSummary(aggregate: agg, position: pos)
            self?.statusBar.onCycleAggregate = { c?.cycleAggregateHandler?() }
        }
        c.changeHandler = { [weak self] _ in self?.refreshTabBar() }
        c.openTableHandler = { [weak self] table, newTab in self?.openTable(table, connection: id, inNewTab: newTab) }
        c.openQueryHandler = { [weak self] sql in self?.openQueryTab(initialSQL: sql, connection: id) }
        c.structureHandler = { [weak self] table in self?.showStructure(of: table, connection: id) }
        c.selectDatabaseHandler = { [weak self] name in
            guard let self, let l = self.live[id] else { return }
            Task { await l.schema.selectDatabase(name) }
        }
        c.showTabHandler = { [weak self] content in
            guard let self, let r = self.tabs.first(where: { $0.content === content }) else { return }
            self.select(r.id)
        }
        c.closeTabHandler = { [weak self] content in
            guard let self, let r = self.tabs.first(where: { $0.content === content }) else { return }
            self.closeTabByID(r.id)
        }
    }

    private func observeSchema(_ l: LiveConnection) {
        let id = l.id
        observers.append(NotificationCenter.default.addObserver(forName: .schemaModelDidChange, object: l.schema, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let l = self.live[id], note.userInfo?["database"] == nil else { return }
                l.context.setCurrentDatabase(l.schema.currentDatabase)
                if self.activeConnectionID == id {
                    self.statusBar.setDatabase(l.schema.currentDatabase)
                    self.updateBreadcrumb()
                }
            }
        })
    }

    private func wirePanel() {
        panel.onNewScratchpad = { [weak self] in self?.newQueryTab(nil) }
        panel.onOpenScratchpad = { [weak self] id, connection in self?.openConsole(id, connection: connection) }
        panel.onInsert = { [weak self] sql, fav in
            guard let self else { return }
            // Into the console on screen; with none, into a new one.
            if let tab = self.activeQueryTab {
                tab.insert(sql, favourite: fav)
            } else if let l = self.activeConnection {
                QueryTabs.open(sql: sql, title: fav?.name, savedQueryID: fav?.id, context: l.context)
            }
        }
        panel.onOpenInNewTab = { [weak self] sql, fav in
            guard let self, let l = self.activeConnection else { NSSound.beep(); return }
            QueryTabs.open(sql: sql, title: fav?.name, savedQueryID: fav?.id, context: l.context)
        }
        panel.onDeletedScratchpad = { [weak self] id in
            guard let self, let tab = QueryTabs.tab(for: id), let r = self.tabs.first(where: { $0.content === tab }) else { return }
            tab.forgetScratchpad()
            self.closeTabByID(r.id)
        }
        panel.connectionsProvider = { [weak self] in
            self?.connectedConnections.map { ($0.id, $0.profile) } ?? []
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification,
                                                                object: split.splitView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveWidths() }
        })
    }

    /// Opens a console from the right sidebar, connecting its connection first when needed.
    private func openConsole(_ id: UUID, connection: UUID) {
        if let l = live[connection] {
            Task { await QueryTabs.openScratchpad(id, context: l.context) }
            return
        }
        // The console shows at once; it attaches to the connection when `adopt` restores its consoles.
        guard let p = profile(connection) else { return }
        Task { [weak self] in
            guard let self, let tab = await QueryTabs.makePending(console: id, profile: p) else { return }
            if !self.tabs.contains(where: { $0.content === tab }) {
                self.wireContext(tab.context, id: connection)
                self.add(tab, key: nil, connection: connection, kind: .console)
            } else { self.debugSelectTab(tab) }
            self.connect(p)
        }
    }

    /// Runs `action` once `id` is connected (gives up after 30 s or when connecting fails).
    private func whenConnected(_ id: UUID, _ action: @escaping @MainActor (LiveConnection) async -> Void) {
        Task { [weak self] in
            for _ in 0..<300 {
                if let l = self?.live[id] { await action(l); return }
                if case .failed? = self?.phases[id] { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The console tab on screen, if the selected tab is one.
    var activeQueryTab: QueryTab? { tabs.first(where: { $0.id == selectedID })?.content as? QueryTab }

    /// The right-click menu of a console tab adds the console's file menu (see `ConsoleMenu.swift`).
    func consoleTabMenu(forTab id: UUID) -> NSMenuItem? {
        guard let tab = tabs.first(where: { $0.id == id })?.content as? QueryTab else { return nil }
        return sidePanel.consoleTabMenuItem(for: tab)
    }

    // MARK: Island widths

    static let panelMin: CGFloat = 240
    static let panelMax: CGFloat = 440
    static let sidebarDefault: CGFloat = 300
    static let panelDefault: CGFloat = 300
    static let contentMin: CGFloat = 400
    /// Margins and gaps around the three islands.
    private static var chromeWidth: CGFloat { ShellTheme.Metrics.windowMargin * 2 + Theme.Colors.islandGap * 2 }

    private var widthsRestored = false
    private var autoCollapsedPanel = false
    private var autoCollapsedSidebar = false

    private func restoreWidths() {
        let prefs = AppServices.shared?.preferences
        let left = prefs?.string("workspace.sidebarWidth").flatMap(Double.init).map { CGFloat($0) } ?? Self.sidebarDefault
        let right = prefs?.string("workspace.panelWidth").flatMap(Double.init).map { CGFloat($0) } ?? Self.panelDefault
        let panelOpen = prefs?.string("workspace.panelOpen") != "off"
        let sidebarOpen = prefs?.string("workspace.sidebarOpen") != "off"
        // A stale or odd saved width falls back into the sane range.
        let l = min(max(left, ShellTheme.Metrics.sidebarMinWidth), ShellTheme.Metrics.sidebarMaxWidth)
        let r = min(max(right, Self.panelMin), Self.panelMax)
        panelItem.isCollapsed = !panelOpen
        sidebarItem.isCollapsed = !sidebarOpen
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyWidths(left: l, right: r)
                self.widthsRestored = true
            }
        }
    }

    private func applyWidths(left: CGFloat, right: CGFloat) {
        let sv = split.splitView
        sv.layoutSubtreeIfNeeded()
        if !sidebarItem.isCollapsed { sv.setPosition(left, ofDividerAt: 0) }
        if !panelItem.isCollapsed { sv.setPosition(sv.bounds.width - right - sv.dividerThickness, ofDividerAt: 1) }
    }

    /// Double-click on a gap: both side islands back to their default widths.
    func resetWidths() {
        applyWidths(left: Self.sidebarDefault, right: Self.panelDefault)
        let prefs = AppServices.shared?.preferences
        prefs?.set(String(format: "%.0f", Double(Self.sidebarDefault)), for: "workspace.sidebarWidth")
        prefs?.set(String(format: "%.0f", Double(Self.panelDefault)), for: "workspace.panelWidth")
    }

    private func saveWidths() {
        guard widthsRestored, NSApp.currentEvent?.type == .leftMouseDragged else { return }
        let prefs = AppServices.shared?.preferences
        if !sidebarItem.isCollapsed, sidebar.view.frame.width > 0 {
            prefs?.set(String(format: "%.0f", Double(sidebar.view.frame.width)), for: "workspace.sidebarWidth")
        }
        if !panelItem.isCollapsed, panel.frame.width > 0, !autoCollapsedPanel {
            prefs?.set(String(format: "%.0f", Double(panel.frame.width)), for: "workspace.panelWidth")
        }
    }

    // MARK: Side island commands

    /// View ▸ Consoles (⌥⌘0) and the header button.
    @objc func toggleScratchpads(_ sender: Any?) { setPanelOpen(panelItem.isCollapsed) }

    func setPanelOpen(_ open: Bool) {
        panelItem.animator().isCollapsed = !open
        autoCollapsedPanel = false
        AppServices.shared?.preferences.set(open ? "on" : "off", for: "workspace.panelOpen")
        header.consolesButton.isOn = open
    }

    /// ⌃⌘H: History in the right sidebar, opened if needed, with the keyboard in its list.
    @objc func showHistory(_ sender: Any?) {
        if panelItem.isCollapsed { setPanelOpen(true) }
        panel.show(page: .history)
        panel.focusList()
    }

    var sidePanel: QuerySidePanel { panel }
    var sideTree: SidebarViewController { sidebar }
    var isPanelOpen: Bool { !panelItem.isCollapsed }
    var isSidebarOpen: Bool { !sidebarItem.isCollapsed }

    // MARK: Commands (responder chain)

    /// ⌘T and File ▸ New Console: for the active connection; with none, a small picker.
    @objc func newQueryTab(_ sender: Any?) {
        if let l = activeConnection {
            openQueryTab(initialSQL: nil, connection: l.id)
            return
        }
        let connected = connectedConnections
        if connected.count == 1 {
            openQueryTab(initialSQL: nil, connection: connected[0].id)
        } else {
            showConsolePicker()
        }
    }

    /// "New console for…": the connections, connected ones first.
    func showConsolePicker() {
        let menu = NSMenu(title: "New Console for")
        let title = NSMenuItem(title: "New Console for", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let ordered = sidebar.profiles.filter { live[$0.id] != nil } + sidebar.profiles.filter { live[$0.id] == nil }
        for p in ordered {
            let item = NSMenuItem(title: p.name, action: #selector(pickConsoleConnection(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.id
            item.image = Self.dot(Theme.Colors.connection(p.color), hollow: live[p.id] == nil)
            if live[p.id] == nil { item.toolTip = "Not connected: connects first" }
            menu.addItem(item)
        }
        guard let view = window?.contentView else { return }
        let point = NSPoint(x: view.bounds.midX - 100, y: view.bounds.midY + 100)
        consolePickerMenu = menu
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// The picker shown last; the screenshot flag reads it.
    private(set) var consolePickerMenu: NSMenu?

    @objc private func pickConsoleConnection(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        newConsole(for: id)
    }

    /// A new console on `id`, connecting it first when needed.
    func newConsole(for id: UUID) {
        if live[id] != nil { openQueryTab(initialSQL: nil, connection: id); return }
        guard let p = profile(id) else { return }
        connect(p)
        whenConnected(id) { [weak self] _ in self?.openQueryTab(initialSQL: nil, connection: id) }
    }

    @objc func closeTab(_ sender: Any?) {
        if let id = selectedID { closeTabByID(id) } else { window?.performClose(nil) }
    }

    @objc func openTable(_ sender: Any?) {
        guard let window, !live.isEmpty else { NSSound.beep(); return }
        if palette == nil {
            palette = OpenTablePalette(
                sources: { [weak self] in self?.paletteSources() ?? [] },
                recents: { [weak self] in self?.recentTables ?? [] },
                onOpen: { [weak self] t, connection in self?.openTable(t, connection: connection, inNewTab: false) })
        }
        palette?.show(over: window)
    }

    /// Tools ▸ Export Table…: the same picker as ⌘P; the chosen table goes to the export sheet.
    @objc func exportTable(_ sender: Any?) {
        guard let window, !live.isEmpty else { NSSound.beep(); return }
        if exportPalette == nil {
            exportPalette = OpenTablePalette(
                sources: { [weak self] in self?.paletteSources() ?? [] },
                recents: { [weak self] in self?.recentTables ?? [] },
                onOpen: { [weak self] t, connection in
                    // After the palette has closed, so the sheet does not fight it for the window.
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.presentExport(t, connection: connection) } }
                })
        }
        exportPalette?.show(over: window)
    }

    func presentExport(_ t: TableSummary, connection: UUID) {
        guard let l = live[connection], let window else { return }
        ExportEntry.present(on: window, choices: [ExportEntry.Choice(title: "Table \(t.name)", detail: "Every row", kind: .table(t))],
                            context: l.context, database: t.database)
    }

    /// Every connected connection's schema, the active one first.
    private func paletteSources() -> [OpenTablePalette.Source] {
        var list = connectedConnections.map { OpenTablePalette.Source(id: $0.id, name: $0.profile.name, model: $0.schema) }
        if let a = activeConnectionID, let i = list.firstIndex(where: { $0.id == a }) { list.insert(list.remove(at: i), at: 0) }
        return list
    }

    /// ⌘R: the tab's own refresh when it has one, else the active connection's databases.
    @objc func refresh(_ sender: Any?) {
        if !sidebar.isFirstResponderInside, let target = tabTarget(for: #selector(CalmQLTabCommands.refresh(_:))) {
            _ = (target as AnyObject).perform(#selector(CalmQLTabCommands.refresh(_:)), with: sender)
            return
        }
        reloadSchema(sender)
    }

    @objc func reloadSchema(_ sender: Any?) {
        if sidebar.isFirstResponderInside, let id = sidebar.selectedConnection(), let l = live[id] {
            Task { await l.schema.reload() }
        } else if let l = activeConnection {
            Task { await l.schema.reload() }
        }
    }

    // MARK: Services

    private func wireServices() {
        let panel = ServicesPanelView(model: services)
        panel.translatesAutoresizingMaskIntoConstraints = false
        root.servicesHost.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: root.servicesHost.topAnchor), panel.bottomAnchor.constraint(equalTo: root.servicesHost.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: root.servicesHost.leadingAnchor), panel.trailingAnchor.constraint(equalTo: root.servicesHost.trailingAnchor),
        ])
        servicesPanel = panel
        panel.onHide = { [weak self] in self?.toggleServices(nil) }
        panel.onUserSelect = { [weak panel] in _ = panel }
        panel.onFocus = { [weak self] _, source in
            if let tab = self?.sourceTab[source] { self?.select(tab) }
        }
        panel.onNewConsole = { [weak self] id in self?.newConsole(for: id) }
        panel.onOpenInConsole = { [weak self] id, sql in self?.openQueryTab(initialSQL: sql, connection: id) }
        panel.onStop = { [weak self] in
            self?.cancelRunning()
        }
        root.servicesHandle.onDrag = { [weak self] delta in
            guard let self else { return }
            let h = min(max(self.root.servicesHeight.constant - delta, 120), max(self.root.view.bounds.height - 260, 160))
            self.root.servicesHeight.constant = h
            self.servicesHeightValue = h
        }
        services.onBusyChange = { [weak self] in
            self?.header.setServicesAlert(false); self?.refreshServicesAlert(); self?.refreshBusy()
        }
        let previous = services.onChange
        services.onChange = { [weak self] in previous?(); self?.refreshServicesAlert() }
        observers.append(NotificationCenter.default.addObserver(forName: .calmqlTableSourceBound, object: nil, queue: .main) { [weak self] n in
            guard let self, let source = n.userInfo?["source"] as? UUID else { return }
            let engine = n.object as AnyObject
            if let rec = self.tabs.first(where: { ($0.content as? TableTab)?.engine === engine }) {
                self.sourceTab[source] = rec.id
                if rec.id == self.selectedID { self.followInServices(rec) }
            }
        })
    }

    private func refreshServicesAlert() {
        header.setServicesAlert(!servicesOpen && services.hasUnreadError)
        servicesPanel?.rebuild()
    }

    /// Table tabs map to their session (console tabs are not mapped: they own their own busy cues).
    private func isBusy(_ tab: UUID) -> Bool {
        services.busySources.contains { sourceTab[$0] == tab }
    }

    /// Spinner on busy tabs, accent bar over the active tab's content, "Running… 1.2 s" in the status bar.
    private func refreshBusy() {
        refreshTabBar()
        var since: Date?
        if let id = selectedID {
            since = sourceTab.filter { $0.value == id }.keys.compactMap { services.runningSince(source: $0) }.min()
        }
        content.setContentBusy(since != nil)
        statusBar.setRunning(since: since)
    }

    private func followInServices(_ record: TabRecord) {
        let source = sourceTab.first(where: { $0.value == record.id })?.key
        servicesPanel?.follow(connection: record.connection, source: source)
    }

    /// Stops the selected session's statement. A table tab is cancelled through its own engine; sessions
    /// with no mapped tab (consoles) fall back to the responder chain, which reaches the focused tab.
    private func cancelRunning() {
        if let source = servicesPanel?.selectedSession?.source,
           let tabID = sourceTab[source], let tab = tabs.first(where: { $0.id == tabID })?.content as? TableTab {
            tab.cancelQuery(nil)
            return
        }
        NSApp.sendAction(Selector(("cancelQuery:")), to: nil, from: nil)
    }

    @objc func toggleServices(_ sender: Any?) {
        let open = !servicesOpen
        root.servicesHost.isHidden = !open
        root.servicesHandle.isHidden = !open
        root.servicesHeight.constant = open ? min(servicesHeightValue, max(root.view.bounds.height - 260, 160)) : 0
        if open, let c = activeConnectionID { services.markRead(connection: c) }
        header.setServicesAlert(false)
        header.servicesButton.isOn = open
        servicesPanel?.rebuild()
    }

    var debugServices: ServicesPanelView? { servicesPanel }

    @objc func selectTab(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, item.tag >= 0, item.tag < tabs.count else { return }
        select(tabs[item.tag].id)
    }

    @objc func selectNextTab(_ sender: Any?) { step(1) }
    @objc func selectPreviousTab(_ sender: Any?) { step(-1) }

    private func step(_ delta: Int) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        select(tabs[(i + delta + tabs.count) % tabs.count].id)
    }

    /// View ▸ Database Explorer (⌃⌘S) and the header button.
    @objc func toggleSidebar(_ sender: Any?) {
        let open = sidebarItem.isCollapsed
        sidebarItem.animator().isCollapsed = !open
        autoCollapsedSidebar = false
        AppServices.shared?.preferences.set(open ? "on" : "off", for: "workspace.sidebarOpen")
        header.explorerButton.isOn = open
    }

    /// Connection ▸ Disconnect: the active connection.
    @objc func disconnect(_ sender: Any?) {
        guard let id = activeConnectionID, live[id] != nil else { NSSound.beep(); return }
        Task { await disconnect(id) }
    }

    @objc func reconnect(_ sender: Any?) {
        guard let id = activeConnectionID else { return }
        reconnectConnection(id)
    }

    @objc func focusSidebarFilter(_ sender: Any?) {
        if sidebarItem.isCollapsed { toggleSidebar(nil) }
        sidebar.focusFilter()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleServices(_:)): item.state = servicesOpen ? .on : .off; return true
        case #selector(selectTab(_:)): return item.tag < tabs.count
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)): return tabs.count > 1
        case #selector(reconnect(_:)): return activeConnectionID.map { live[$0] != nil && phases[$0] != .reconnecting } ?? false
        case #selector(disconnect(_:)): return activeConnection != nil
        case #selector(newQueryTab(_:)): return !live.isEmpty || !sidebar.profiles.isEmpty
        case #selector(openTable(_:)), #selector(exportTable(_:)), #selector(openProcessList(_:)), #selector(openMetricsBoard(_:)),
             #selector(reloadSchema(_:)):
            return !live.isEmpty
        case #selector(openDiagram(_:)): return !live.isEmpty
        case #selector(toggleSidebar(_:)):
            item.state = sidebarItem.isCollapsed ? .off : .on
            return true
        case #selector(toggleScratchpads(_:)):
            item.state = panelItem.isCollapsed ? .off : .on
            return true
        default: return true
        }
    }

    /// Sends Run, Cancel, Export and Apply Edits to the active tab even when focus is in the sidebar.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        tabTarget(for: action) ?? super.supplementalTarget(forAction: action, sender: sender)
    }

    private func tabTarget(for action: Selector) -> AnyObject? {
        guard let tab = tabs.first(where: { $0.id == selectedID }) else { return nil }
        var candidates: [AnyObject] = [tab.content, tab.content.view]
        if let vc = tab.content.view.nextResponder as? NSViewController { candidates.append(vc) }
        return candidates.first { ($0 as? NSObject)?.responds(to: action) == true }
    }

    // MARK: Tabs

    private func openTable(_ table: TableSummary, connection: UUID, inNewTab: Bool) {
        guard let l = live[connection] else { return }
        recentTables.removeAll { $0 == table.id }
        recentTables.insert(table.id, at: 0)
        let key = "table:\(connection.uuidString):\(table.id)"
        if !inNewTab, let existing = tabs.first(where: { $0.key == key }) {
            select(existing.id)
            return
        }
        add(WorkspaceTabs.factory.makeTableTab(table: table, context: l.context), key: key, connection: connection,
            kind: .table, table: table)
    }

    // Tools (Sources/CalmQL/Tools): one of each per connection.
    @objc func openProcessList(_ sender: Any?) { if !live.isEmpty { showProcessList() } else { NSSound.beep() } }

    @discardableResult
    func showProcessList() -> ProcessListTab {
        let l = activeConnection ?? connectedConnections[0]
        let key = "tool:processes:\(l.id.uuidString)"
        if let existing = tabs.first(where: { $0.key == key }), let tab = existing.content as? ProcessListTab {
            select(existing.id)
            return tab
        }
        let tab = ToolsTabs.makeProcessList(context: l.context)
        add(tab, key: key, connection: l.id, kind: .tool)
        return tab
    }

    @objc func openMetricsBoard(_ sender: Any?) { if !live.isEmpty { showMetrics() } else { NSSound.beep() } }

    @discardableResult
    func showMetrics() -> MetricsTab {
        let l = activeConnection ?? connectedConnections[0]
        let key = "tool:metrics:\(l.id.uuidString)"
        if let existing = tabs.first(where: { $0.key == key }), let tab = existing.content as? MetricsTab {
            select(existing.id)
            return tab
        }
        let tab = ToolsTabs.makeMetrics(context: l.context)
        add(tab, key: key, connection: l.id, kind: .tool)
        return tab
    }

    // Diagram (Sources/CalmQL/Tools/Diagram): one tab per database. `focus` shows one table and its neighbours.
    @objc func openDiagram(_ sender: Any?) { if !live.isEmpty { showDiagram() } else { NSSound.beep() } }

    @discardableResult
    func showDiagram(connection: UUID? = nil, database: String? = nil, focus: String? = nil) -> DiagramTab? {
        guard let l = connection.flatMap({ live[$0] }) ?? activeConnection ?? connectedConnections.first,
              let db = database ?? l.context.currentDatabase ?? l.schema.currentDatabase ?? l.schema.userDatabases.first else {
            NSSound.beep()
            return nil
        }
        let key = "tool:diagram:\(l.id.uuidString):\(db)"
        if let existing = tabs.first(where: { $0.key == key }), let tab = existing.content as? DiagramTab {
            tab.show(focus: focus)
            select(existing.id)
            return tab
        }
        let tab = DiagramTabs.make(context: l.context, database: db, focus: focus)
        add(tab, key: key, connection: l.id, kind: .tool)
        return tab
    }

    func showStructure(of table: TableSummary, connection: UUID) {
        guard let l = live[connection] else { return }
        let key = "structure:\(connection.uuidString):\(table.id)"
        if let existing = tabs.first(where: { $0.key == key }) {
            select(existing.id)
            return
        }
        add(WorkspaceTabs.factory.makeStructureTab(table: table, context: l.context), key: key, connection: connection,
            kind: .structure, table: table)
    }

    private func openQueryTab(initialSQL: String?, connection: UUID) {
        guard let l = live[connection] else { return }
        add(WorkspaceTabs.factory.makeQueryTab(initialSQL: initialSQL, context: l.context), key: nil, connection: connection,
            kind: .console)
    }

    /// Tabs of one connection stay together (when grouping is on, the default).
    private(set) var groupTabs = true

    /// New tabs open next to the selected one. With grouping on and the selected tab of another connection, they
    /// go after the last tab of their own connection, so each connection's tabs stay together.
    private func add(_ tabContent: WorkspaceTabContent, key: String?, connection: UUID, kind: TabRecord.Kind,
                     table: TableSummary? = nil) {
        let record = TabRecord(content: tabContent, key: key, connection: connection, kind: kind, table: table)
        let selected = tabs.firstIndex(where: { $0.id == selectedID })
        if let i = selected, !groupTabs || tabs[i].connection == connection {
            tabs.insert(record, at: i + 1)
        } else if groupTabs, let last = tabs.lastIndex(where: { $0.connection == connection }) {
            tabs.insert(record, at: last + 1)
        } else {
            tabs.append(record)
        }
        select(record.id)
        if tabContent is QueryTab { NotificationCenter.default.post(name: .calmqlScratchpadsDidChange, object: connection) }
    }

    private func select(_ id: UUID) {
        guard let record = tabs.first(where: { $0.id == id }) else { return }
        let changed = selectedID != id
        selectedID = id
        lastTab[record.connection] = id
        content.show(record.content.view)
        refreshTabBar()
        followInServices(record)
        if changed { statusBar.setMessage(nil); statusBar.setSelectionSummary(aggregate: nil, position: nil) }
        window?.makeFirstResponder(record.content.view)
        updateChrome(animated: true)
        refreshBusy()
    }

    /// Table, structure and tool tabs say which connection they belong to: `orders [shop]`. Consoles name
    /// themselves.
    private func title(of r: TabRecord) -> String {
        let base = r.content.tabTitle
        guard r.kind != .console, let p = profile(r.connection), !base.hasSuffix("]") else { return base }
        return "\(base) [\(p.name)]"
    }

    func refreshTabBar() {
        let items = tabs.map { r -> TabBarItem in
            let p = profile(r.connection)
            let db = (r.content as? QueryTab)?.runner.database ?? r.table?.database
            return TabBarItem(id: r.id, title: title(of: r), icon: r.content.tabIcon, dirty: r.content.hasUnsavedChanges,
                              color: p.map { Theme.Colors.connection($0.color) },
                              production: p?.environment == .production,
                              tooltip: [p?.name, db].compactMap { $0 }.joined(separator: " · "),
                              connection: r.connection, busy: isBusy(r.id))
        }
        content.tabBar.reload(items: items, selected: selectedID)
        if selectedID != nil { updateBreadcrumb() }
    }

    func closeTabByID(_ id: UUID) {
        guard let record = tabs.first(where: { $0.id == id }), closingTabs.insert(id).inserted else { return }
        Task {
            let ok = await record.content.tabWillClose()
            closingTabs.remove(id)
            guard ok else { return }
            removeTab(record, askedAlready: true)
        }
    }

    /// Closes these tabs one after another, asking each; stops at the first that says no.
    private func closeTabs(_ ids: [UUID]) {
        Task {
            for id in ids {
                guard let record = tabs.first(where: { $0.id == id }), closingTabs.insert(id).inserted else { continue }
                let ok = await record.content.tabWillClose()
                closingTabs.remove(id)
                guard ok else { return }
                removeTab(record, askedAlready: true)
            }
        }
    }

    private func removeTab(_ record: TabRecord, askedAlready: Bool) {
        guard let i = tabs.firstIndex(where: { $0.id == record.id }) else { return }
        tabs.remove(at: i)
        for (source, tab) in sourceTab where tab == record.id { services.markClosed(source: source); sourceTab[source] = nil }
        record.content.tabDidClose()
        if lastTab[record.connection] == record.id { lastTab[record.connection] = nil }
        if selectedID == record.id {
            let next = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)]
            selectedID = next?.id
            content.show(next?.content.view)
            if let next { window?.makeFirstResponder(next.content.view) }
            statusBar.setMessage(nil)
            statusBar.setSelectionSummary(aggregate: nil, position: nil)
        }
        refreshTabBar()
        updateChrome(animated: true)
    }

    /// Group Tabs by Connection: on, the tabs are put in connection order (stable inside each connection).
    func setGroupTabs(_ on: Bool) {
        groupTabs = on
        AppServices.shared?.preferences.set(on ? "on" : "off", for: "workspace.groupTabs")
        if on {
            var order: [UUID] = []
            for r in tabs where !order.contains(r.connection) { order.append(r.connection) }
            tabs = order.flatMap { c in tabs.filter { $0.connection == c } }
            refreshTabBar()
        }
    }

    // TabBarDelegate
    func tabBar(_ bar: TabBarView, didSelect id: UUID) { select(id) }
    func tabBar(_ bar: TabBarView, didClose id: UUID) { closeTabByID(id) }
    func tabBar(_ bar: TabBarView, didReorder ids: [UUID]) {
        tabs = ids.compactMap { id in tabs.first { $0.id == id } }
        refreshTabBar()
    }
    func tabBarDidRequestNewTab(_ bar: TabBarView) { newQueryTab(nil) }
    var tabsGroupedByConnection: Bool { groupTabs }

    func tabBar(_ bar: TabBarView, perform command: TabBarCommand, on id: UUID?) {
        switch command {
        case .close: if let id { closeTabByID(id) }
        case .closeOthers: closeTabs(tabs.map(\.id).filter { $0 != id })
        case .closeAll: closeTabs(tabs.map(\.id))
        case .closeConnection:
            guard let id, let c = tabs.first(where: { $0.id == id })?.connection else { return }
            closeTabs(tabs.filter { $0.connection == c }.map(\.id))
        case .toggleGrouping: setGroupTabs(!groupTabs)
        }
    }

    // SidebarDelegate
    func sidebar(_ sidebar: SidebarViewController, open table: TableSummary, connection: UUID, inNewTab: Bool) {
        openTable(table, connection: connection, inNewTab: inNewTab)
    }
    func sidebar(_ sidebar: SidebarViewController, showStructureOf table: TableSummary, connection: UUID) {
        showStructure(of: table, connection: connection)
    }
    func sidebar(_ sidebar: SidebarViewController, openQuery sql: String, connection: UUID) {
        openQueryTab(initialSQL: sql, connection: connection)
    }
    func sidebar(_ sidebar: SidebarViewController, reload connection: UUID?) {
        if let id = connection, let l = live[id] { Task { await l.schema.reload() } } else { reloadSchema(nil) }
    }
    func sidebar(_ sidebar: SidebarViewController, didSelectDatabase database: String, connection: UUID) {
        guard let l = live[connection] else { return }
        Task { await l.schema.selectDatabase(database) }
    }
    func sidebar(_ sidebar: SidebarViewController, newConsoleIn database: String?, sql: String?, connection: UUID) {
        guard let l = live[connection] else { return }
        QueryTabs.open(sql: sql, database: database, context: l.context)
    }
    func sidebar(_ sidebar: SidebarViewController, connect profile: ConnectionProfile) {
        // Not from inside the outline's expand handling.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.connect(profile) } }
    }
    func sidebarSelectionDidChange(_ sidebar: SidebarViewController) {
        let id = sidebar.selectedConnection()
        if id != treeConnection {
            treeConnection = id
            if tabs.isEmpty { updateChrome(animated: true) }
        }
        if selectedID == nil { updateBreadcrumb() }
        DatabaseMenuFiller.shared.refresh()
    }

    /// The explorer's "Jump to Console": the consoles island, on the selected connection.
    func sidebarJumpToConsoles(_ sidebar: SidebarViewController, connection: UUID?) {
        if panelItem.isCollapsed { setPanelOpen(true) }
        if let connection, live[connection] != nil { panel.setActiveConnection(connection) }
        panel.show(page: .scratchpads)
        panel.focusList()
    }

    func sidebar(_ sidebar: SidebarViewController, perform action: SidebarConnectionAction, on profile: ConnectionProfile) {
        let id = profile.id
        switch action {
        case .newConsole: newConsole(for: id)
        case .disconnect: Task { await disconnect(id) }
        case .reconnect: reconnectConnection(id)
        case .refresh: if let l = live[id] { Task { await l.schema.reload() } }
        case .edit: presentForm(for: profile)
        case .duplicate: duplicate(profile)
        case .delete: confirmDelete(profile)
        case .processList:
            treeConnection = id
            if let r = tabs.first(where: { $0.id == selectedID }), r.connection != id { selectedID = nil }
            showProcessList()
        case .metrics:
            treeConnection = id
            if let r = tabs.first(where: { $0.id == selectedID }), r.connection != id { selectedID = nil }
            showMetrics()
        }
    }

    // MARK: Editing connections

    func presentForm(for profile: ConnectionProfile?, prefill: ((ConnectionFormModel) -> Void)? = nil) {
        guard let services = AppServices.shared, let window else { return }
        Task {
            let groups = await services.store.groups
            let model = ConnectionFormModel(profile: profile, groups: groups)
            prefill?(model)
            let controller = ConnectionFormController(model: model)
            let sheet = NSWindow(contentViewController: controller)
            model.onSave = { [weak self] saved, password in
                let secrets = services.secrets
                // Only used to see if it changed; never stored or logged.
                let oldPassword: String? = model.isNew ? nil : (try? await Task.detached { try secrets.password(for: saved.id) }.value) ?? nil
                if model.isNew { try await services.store.add(saved) } else { try await services.store.update(saved) }
                try await Task.detached {
                    if password.isEmpty { try secrets.deletePassword(for: saved.id) } else { try secrets.setPassword(password, for: saved.id) }
                }.value
                await self?.loadProfiles()
                self?.savedProfileChanged(saved, passwordChanged: !model.isNew && (oldPassword ?? "") != password)
            }
            model.onClose = { [weak window, weak sheet] in
                if let window, let sheet { window.endSheet(sheet) }
            }
            window.beginSheet(sheet, completionHandler: nil)
            if let profile {
                let id = profile.id
                let secrets = services.secrets
                let pw = try? await Task.detached { try secrets.password(for: id) }.value
                if let pw = pw ?? nil, !pw.isEmpty { model.setLoadedPassword(pw) }
                else { await model.offerImportedPassword(for: profile, reader: services.importedPasswords, secrets: secrets) }
            }
        }
    }

    /// File ▸ New Connection… while the main window is in front.
    @objc func newConnection(_ sender: Any?) { presentForm(for: nil) }

    func duplicate(_ p: ConnectionProfile) {
        guard let services = AppServices.shared else { return }
        Task {
            if let copy = try? await services.store.duplicate(id: p.id) {
                let secrets = services.secrets
                let src = p.id
                try? await Task.detached {
                    if let pw = try secrets.password(for: src) { try secrets.setPassword(pw, for: copy.id) }
                }.value
            }
            await loadProfiles()
        }
    }

    private func tellProblem(_ title: String, _ detail: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    func confirmDelete(_ p: ConnectionProfile) {
        guard let window, let services = AppServices.shared else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(p.name)”?"
        alert.informativeText = AppServices.deleteWarning
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                guard let self else { return }
                let result = await services.deleteConnection(p)
                guard result.deleted else {
                    if let problem = result.problems.first { self.tellProblem("The connection was not deleted.", problem) }
                    return
                }
                self.extraProfiles.removeAll { $0.id == p.id }
                await self.loadProfiles()
                if !result.problems.isEmpty { self.tellProblem("Some saved data could not be removed.", result.problems.joined(separator: "\n")) }
            }
        }
    }

    // MARK: Connection health

    private func startHealthChecks(_ l: LiveConnection) {
        l.health?.cancel()
        let id = l.id
        l.health = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, let l = self.live[id] else { return }
                guard self.phases[id] == .connected else { continue }
                do {
                    _ = try await l.session.schema.databases()
                } catch {
                    guard !Task.isCancelled else { return }
                    self.connectionLost(id, error.calmqlMessage)
                }
            }
        }
    }

    private func connectionLost(_ id: UUID, _ message: String) {
        setPhase(.lost(message), for: id)
        let name = profile(id)?.name ?? "The connection"
        content.showBanner("\(name): connection lost. \(message)", actionTitle: "Reconnect") { [weak self] in self?.reconnectConnection(id) }
    }

    /// Debug flag support: shows the lost-connection banner without breaking anything.
    func simulateLoss() {
        if let id = activeConnectionID { connectionLost(id, "The server closed the connection.") }
    }

    /// Closes the connection and opens it again from the saved settings (a new session, so every setting applies).
    /// A session opened with "Open Read-Only" stays read-only unless `keepForcedReadOnly` is false.
    @discardableResult
    func reconnectWithSaved(_ id: UUID, keepForcedReadOnly: Bool = true) async -> Bool {
        guard let l = live[id] else { return false }
        let forced = keepForcedReadOnly && l.forcedReadOnly
        guard await disconnect(id), let saved = savedProfile(id) ?? profile(id) else { return false }
        if forced {
            try? await connectNow(saved, forceReadOnly: true)
        } else if saved.environment == .production && !saved.readOnly && showsReconnectSheet {
            connect(saved)
        } else {
            try? await connectNow(saved, forceReadOnly: false)
        }
        return true
    }

    /// Reconnect uses the saved settings. If they differ from the open session, that means a new session.
    func reconnectConnection(_ id: UUID) {
        guard let l = live[id], phases[id] != .reconnecting else { return }
        if let saved = savedProfile(id), l.change(saved: saved, passwordChanged: false).needsReconnect {
            Task { await reconnectWithSaved(id) }
            return
        }
        reconnectCounts[id, default: 0] += 1
        setPhase(.reconnecting, for: id)
        content.showBanner("Reconnecting \(l.profile.name)…", actionTitle: "Reconnect", busy: true, action: nil)
        Task {
            await l.session.close()
            do {
                try await l.session.open()
                setPhase(.connected, for: id)
                content.hideBanner()
                NotificationCenter.default.post(name: .calmqlSessionReconnected, object: l.session)
                await l.schema.reload()
            } catch {
                connectionLost(id, error.calmqlMessage)
            }
        }
    }

    // MARK: Closing

    /// Asks every tab if it may close. Used when the window closes and when the app quits.
    func confirmClose() async -> Bool {
        for record in tabs {
            if !(await record.content.tabWillClose()) { return false }
        }
        return true
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        fold(forWidth: frameSize.width)
        return frameSize
    }

    /// Before the window gets narrower than the islands allow, fold the right island, then the left one.
    func fold(forWidth width: CGFloat) {
        let left = sidebarItem.isCollapsed ? 0 : max(sidebar.view.frame.width, ShellTheme.Metrics.sidebarMinWidth)
        let right = panelItem.isCollapsed ? 0 : max(panel.frame.width, Self.panelMin)
        let room = width - Self.contentMin - Self.chromeWidth
        if room < left + right, !panelItem.isCollapsed {
            panelItem.isCollapsed = true
            autoCollapsedPanel = true
        }
        if room < left, !sidebarItem.isCollapsed {
            sidebarItem.isCollapsed = true
            autoCollapsedSidebar = true
        }
        header.explorerButton.isOn = !sidebarItem.isCollapsed
        header.consolesButton.isOn = !panelItem.isCollapsed
    }

    private func unfoldIfRoom() {
        guard let window, autoCollapsedSidebar || autoCollapsedPanel else { return }
        let width = window.frame.width - Self.chromeWidth
        if autoCollapsedSidebar, width >= Self.contentMin + Self.sidebarDefault + 40 {
            sidebarItem.isCollapsed = false
            autoCollapsedSidebar = false
        }
        let left = sidebarItem.isCollapsed ? 0 : sidebar.view.frame.width
        if autoCollapsedPanel, width >= Self.contentMin + left + Self.panelDefault + 40 {
            panelItem.isCollapsed = false
            autoCollapsedPanel = false
        }
        header.explorerButton.isOn = !sidebarItem.isCollapsed
        header.consolesButton.isOn = !panelItem.isCollapsed
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closeApproved { return true }
        guard !isClosingWindow else { return false }
        isClosingWindow = true
        Task {
            let ok = await confirmClose()
            isClosingWindow = false
            if ok {
                closeApproved = true
                window?.close()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        for l in live.values { l.health?.cancel() }
        palette?.close()
        exportPalette?.close()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        window?.delegate = nil
        AppServices.shared?.mainWindowDidClose(self)
    }

    /// Skips the tab prompts. The app is quitting and has already asked.
    func markCloseApproved() { closeApproved = true }

    /// Every open session, for quitting.
    var sessions: [Session] { live.values.map(\.session) }

    // MARK: Helpers for the tree menu (TreeMenu.swift)

    /// This connection's open tabs (each owns one server connection), for Tools ▸ Manage Sessions.
    func tabSummaries(of connection: UUID) -> [(id: UUID, title: String)] {
        tabs.filter { $0.connection == connection }.map { ($0.id, title(of: $0)) }
    }

    /// The connection's most recent console tab, focused; false when it has none.
    func focusConsole(of connection: UUID) -> Bool {
        guard let r = tabs.last(where: { $0.connection == connection && $0.kind == .console }) else { return false }
        select(r.id)
        return true
    }

    /// Navigation ▸ Scroll from Active Tab: the active tab's node, selected in the tree.
    func revealActiveTab() {
        guard selectedID != nil, let last = breadcrumb().last else { NSSound.beep(); return }
        revealInTree(last.path)
    }

    // MARK: Debug helpers used by launch flags and self-tests

    func debugOpenTables(named names: [String]) {
        Task {
            guard let l = activeConnection ?? connectedConnections.first else { return }
            for _ in 0..<50 where l.schema.state != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
            for n in names {
                if let t = l.schema.tables.first(where: { $0.name == n }) { openTable(t, connection: l.id, inNewTab: false) }
            }
            UIDebugFlags.run(context: l.context, window: window, tables: l.schema.tables)
        }
    }

    func debugOpenTable(_ t: TableSummary, connection: UUID) { openTable(t, connection: connection, inNewTab: false) }

    func debugShowPalette() {
        Task {
            guard let l = activeConnection ?? connectedConnections.first else { return }
            for _ in 0..<50 where l.schema.state != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
            openTable(nil)
        }
    }

    func debugOpenQueryTab(_ sql: String, connection: UUID? = nil) {
        guard let id = connection ?? activeConnectionID ?? connectedConnections.first?.id else { return }
        openQueryTab(initialSQL: sql, connection: id)
    }

    /// The chrome as the self-test sees it.
    var debugChrome: (title: String, strip: NSColor, badges: [String]) {
        (window?.title ?? "", content.strip.color,
         header.badgeStack.arrangedSubviews.compactMap { ($0 as? PillView)?.accessibilityLabel() })
    }

    var debugTabTitles: [String] { content.tabBar.items.map(\.title) }
    var debugTabBar: TabBarView { content.tabBar }
    var debugBreadcrumb: [String] { statusBar.segments.map(\.title) }
    var debugHeader: HeaderBarView { header }

    var tabConnections: [UUID] { tabs.map(\.connection) }
    var tabContents: [WorkspaceTabContent] { tabs.map(\.content) }
    func debugSelectTab(_ content: WorkspaceTabContent) {
        if let r = tabs.first(where: { $0.content === content }) { select(r.id) }
    }
}
