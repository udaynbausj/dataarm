import AppKit
import DataArmCore

/// `--selftest-shell`: checks of the main window's shell against the Docker test database (port 33306).
/// Tab titles, the breadcrumb, columns read lazily, remembered expansion without auto-connecting, tab commands.
@MainActor
enum ShellSelfTest {
    private static var total = 0
    private static var failures = 0

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await runAll()
            print(failures == 0 ? "shell selftest: all \(total) checks passed" : "shell selftest: \(failures) of \(total) failed")
            fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("PASS \(name)") } else {
            failures += 1
            let d = detail()
            print("FAIL \(name)" + (d.isEmpty ? "" : " — \(d)"))
        }
        fflush(stdout)
    }

    private static func wait(_ seconds: Double = 5, until condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private static func profile(_ name: String, env: ConnectionEnvironment = .local) -> ConnectionProfile {
        ConnectionProfile(name: name, group: nil, environment: env, color: env == .production ? .red : .green,
                          host: "127.0.0.1", port: 33306, user: "root", database: "dataarm_shop",
                          tls: .preferred, readOnly: env == .production)
    }

    static func runAll() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-shell-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let services = AppServices(options: LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path]))
        AppServices.shared = services
        QueryStores.directoryOverride = dir
        QueryStores.preferencesOverride = services.preferences
        QueryStores.reset()

        // A saved connection the user had open last time: remembered, but not connected at launch.
        let remembered = profile("remembered-local")
        _ = try? await services.store.load()
        try? await services.store.add(remembered)
        services.preferences.set([remembered.id.uuidString], for: "main.expandedConnections")

        // Pure: shortening keeps the connection part.
        let attrs: [NSAttributedString.Key: Any] = [.font: ShellTheme.Fonts.chrome]
        let short = TabTitle.fit("shipping_notification_preference_log [Storefront]", width: 190, attributes: attrs)
        check("tab title shortens in the middle and keeps [Connection]", short.hasSuffix(" [Storefront]") && short.contains("…")
              && short.hasPrefix("ship"), short)

        let wc = WorkspaceWindowController()
        _ = wc.window
        let tree = wc.sideTree
        _ = tree.view
        _ = await wait(3) { tree.visibleConnectionNames.contains("remembered-local") }
        check("remembered connection is listed", tree.visibleConnectionNames.contains("remembered-local"), "\(tree.visibleConnectionNames)")
        check("remembered expansion does not connect at launch", tree.isRemembered(connection: remembered.id)
              && !tree.isExpanded(connection: remembered.id) && wc.live[remembered.id] == nil
              && (wc.phases[remembered.id] ?? .disconnected) == .disconnected)

        guard let dev = try? await LiveConnection.open(profile("dev-docker"), secrets: InMemorySecretStore(), password: "dataarm"),
              let prod = try? await LiveConnection.open(profile("prod-replica", env: .production), secrets: InMemorySecretStore(), password: "dataarm")
        else {
            check("open the Docker database twice", false)
            return
        }
        wc.adopt(dev)
        wc.adopt(prod)
        _ = await wait(5) { dev.schema.state == .loaded && prod.schema.state == .loaded }
        check("empty state hint when nothing is open", wc.tabContents.isEmpty)

        // Columns are read only when a table is expanded.
        guard let orders = dev.schema.tables.first(where: { $0.name == "orders" }) else {
            check("dataarm_shop.orders exists", false)
            return
        }
        tree.expand(database: "dataarm_shop", connection: dev.id)
        _ = await wait(3) { tree.visibleEntryNames.contains("dataarm_shop.orders") }
        check("columns not read before the table is expanded", dev.schema.structure(of: orders) == nil)
        tree.expandTable("dataarm_shop.orders", connection: dev.id)
        _ = await wait(5) { !tree.visibleColumnNames(of: "dataarm_shop.orders").isEmpty }
        let cols = tree.visibleColumnNames(of: "dataarm_shop.orders")
        check("expanding a table lists its columns", cols.first == "id" && cols.count > 3, "\(cols)")
        check("folders are lower-case with counts", tree.visibleRowTitles.contains { $0.hasPrefix("tables  ") }, "\(tree.visibleRowTitles.prefix(12))")

        // Refresh: the model says "refreshing" while it runs, counts overlaps, and always turns off again.
        check("not refreshing before a refresh", !dev.schema.isRefreshing && dev.schema.refreshCount == 0)
        let r1 = Task { await dev.schema.reload() }
        let r2 = Task { await dev.schema.refresh("dataarm_shop") }
        await Task.yield()
        check("refresh turns the state on", dev.schema.isRefreshing, "count \(dev.schema.refreshCount)")
        check("overlapping refreshes are counted", dev.schema.refreshCount == 2, "count \(dev.schema.refreshCount)")
        await r1.value
        await r2.value
        check("refresh turns the state off", !dev.schema.isRefreshing && dev.schema.refreshCount == 0, "count \(dev.schema.refreshCount)")
        _ = await wait(2) { !tree.isRefreshSpinnerShown(connection: dev.id) }
        check("refresh spinner is not left on the row", !tree.isRefreshSpinnerShown(connection: dev.id))

        // Tabs: titles carry the connection; the breadcrumb follows the active tab.
        wc.debugOpenTable(orders, connection: dev.id)
        _ = await wait(2) { !wc.debugTabTitles.isEmpty }
        check("table tab title is name [Connection]", wc.debugTabTitles == ["orders [dev-docker]"], "\(wc.debugTabTitles)")
        check("breadcrumb of a table tab", wc.debugBreadcrumb == ["Database", "dev-docker", "dataarm_shop", "tables", "orders"],
              "\(wc.debugBreadcrumb)")
        if let prodOrders = prod.schema.tables.first(where: { $0.name == "orders" }) {
            wc.debugOpenTable(prodOrders, connection: prod.id)
        }
        check("production tab: PRODUCTION pill in the header", wc.debugChrome.badges.contains("Production"), "\(wc.debugChrome.badges)")
        check("tabs grouped by connection by default", wc.tabsGroupedByConnection && wc.tabConnections == [dev.id, prod.id])

        // A breadcrumb click selects that node in the tree.
        wc.revealInTree(.object(dev.id, "dataarm_shop", "customers"))
        check("breadcrumb step reveals the node in the tree", tree.selectedEntryName == "dataarm_shop.customers", tree.selectedEntryName ?? "nil")

        // Grouping off: a new tab opens next to the selected one even across connections.
        if let first = wc.tabContents.first { wc.debugSelectTab(first) }
        wc.setGroupTabs(false)
        if let customers = prod.schema.tables.first(where: { $0.name == "customers" }) { wc.debugOpenTable(customers, connection: prod.id) }
        check("grouping off: new tab goes next to the selected one", wc.tabConnections == [dev.id, prod.id, prod.id]
              && wc.debugTabTitles[1] == "customers [prod-replica]", "\(wc.debugTabTitles)")
        wc.setGroupTabs(true)

        // Tab commands.
        let menu = wc.debugTabBar.commandMenu(for: nil, includeClose: false)
        check("⋮ menu has the close commands and grouping", menu.items.map(\.title).filter { !$0.isEmpty }
              == ["Close Others", "Close All", "Close Tabs of This Connection", "Group Tabs by Connection"], "\(menu.items.map(\.title))")
        wc.tabBar(wc.debugTabBar, perform: .closeConnection, on: wc.debugTabBar.selectedID)
        _ = await wait(3) { !wc.tabConnections.contains(prod.id) }
        check("Close Tabs of This Connection", wc.tabConnections == [dev.id], "\(wc.debugTabTitles)")

        // Switcher menu lists connections and the environment filter.
        let switcher = wc.switcherMenu().items.map(\.title)
        check("switcher lists connected connections and the environment filter",
              switcher.contains("dev-docker") && switcher.contains("prod-replica") && switcher.contains("Environment")
              && switcher.contains("remembered-local"), "\(switcher)")

        await treeMenuChecks(wc, services: services, remembered: remembered, dev: dev, prod: prod, orders: orders)

        await closeChecks(wc, dev: dev)

        _ = await wc.confirmClose()
        wc.markCloseApproved()
        _ = await wc.disconnect(prod.id)
        _ = await wc.disconnect(dev.id)
    }

    // MARK: ⌘W on consoles

    /// Opens a console on `l` and runs one statement, so the tab has a server connection of its own.
    private static func consoleWithConnection(_ wc: WorkspaceWindowController, _ l: LiveConnection) async -> QueryTab? {
        let before = wc.tabContents.map { ObjectIdentifier($0) }
        l.context.openQueryTab(initialSQL: "")
        guard wc.tabContents.count == before.count + 1,
              let tab = wc.tabContents.first(where: { !before.contains(ObjectIdentifier($0)) }) as? QueryTab else { return nil }
        tab.editor.text = "SELECT 1"
        tab.editor.selectedRange = NSRange(location: 0, length: 0)
        tab.run(.current)
        _ = await tab.runTask?.value
        return tab
    }

    /// Presses ⌘W on `tab` and returns how long until it is gone from the window (nil if it never goes).
    private static func closeWithCommandW(_ wc: WorkspaceWindowController, _ tab: QueryTab, within limit: Double = 5) async -> Duration? {
        let count = wc.tabContents.count
        wc.debugSelectTab(tab)
        let start = ContinuousClock.now
        wc.closeTab(nil)
        while wc.tabContents.count == count {
            if ContinuousClock.now - start > .seconds(limit) { return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return ContinuousClock.now - start
    }

    private static func ms(_ d: Duration?) -> String {
        guard let d else { return "never" }
        return String(format: "%.0f ms", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
    }

    private static func closeChecks(_ wc: WorkspaceWindowController, dev: LiveConnection) async {
        let base = wc.tabContents.count

        // An idle console with an open connection goes at once.
        if let tab = await consoleWithConnection(wc, dev) {
            let serverID = await tab.runner.connection?.connectionID
            let t = await closeWithCommandW(wc, tab)
            print("MEASURED ⌘W on an idle console: \(ms(t))")
            check("⌘W: an idle console with a connection is gone within 100 ms", t != nil && t! < .milliseconds(100), ms(t))
            // The server stops seeing the connection soon after the tab is gone.
            var closed = false
            if let serverID, let probe = try? await dev.session.makeQueryConnection() {
                let end = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < end {
                    let r = try? await probe.run("SELECT COUNT(*) FROM information_schema.processlist WHERE id = \(serverID)")
                    if case .text("0")? = r?.rows.first?.first { closed = true; break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                await probe.close()
            }
            check("⌘W: the console's server connection ends up closed", closed)
        } else {
            check("⌘W: open a console", false)
        }

        // A console in the middle of a long query goes at once, and the app is still usable.
        if let tab = await consoleWithConnection(wc, dev) {
            tab.editor.text = "SELECT SLEEP(20)"
            tab.run(.current)
            _ = await wait(3) { tab.runner.isRunning }
            try? await Task.sleep(for: .milliseconds(300))
            let t = await closeWithCommandW(wc, tab)
            print("MEASURED ⌘W on a console running SELECT SLEEP(20): \(ms(t))")
            check("⌘W: a console running SELECT SLEEP(20) is gone within 100 ms", t != nil && t! < .milliseconds(100), ms(t))
            let ended = await wait(3) { !tab.runner.isRunning }
            check("⌘W: the abandoned query ends by itself", ended)
            if let next = await consoleWithConnection(wc, dev) {
                let one: String? = {
                    if let item = next.items.first, case .rows(let r) = item.outcome, case .text(let c)? = r.rows.first?.first { return c }
                    return nil
                }()
                check("⌘W: a new console runs SELECT 1 right after", one == "1", one ?? "nil")
                _ = await closeWithCommandW(wc, next)
            } else {
                check("⌘W: a new console opens right after", false)
            }
        } else {
            check("⌘W: open a console for the long query", false)
        }

        // Five in a row.
        var five: [QueryTab] = []
        for _ in 0..<5 { if let t = await consoleWithConnection(wc, dev) { five.append(t) } }
        check("⌘W: five consoles opened", five.count == 5)
        let start = ContinuousClock.now
        for t in five { _ = await closeWithCommandW(wc, t) }
        let all = ContinuousClock.now - start
        print("MEASURED ⌘W five consoles in a row: \(ms(all))")
        check("⌘W: five consoles in a row leave no tab within 500 ms (about 230 ms measured)", wc.tabContents.count == base && all < .milliseconds(500), "\(wc.tabContents.count) tabs, \(ms(all))")

        // An open transaction still asks first. No real dialog: the test answer stands in.
        if let tab = await consoleWithConnection(wc, dev) {
            await tab.setManual(true)
            tab.editor.text = "UPDATE orders SET quantity = quantity WHERE id = 1"
            tab.run(.current)
            _ = await tab.runTask?.value
            let count = wc.tabContents.count
            var asked: String?
            QueryTab.transactionAnswerOverride = { asked = $0; return .cancel }
            wc.debugSelectTab(tab)
            wc.closeTab(nil)
            try? await Task.sleep(for: .milliseconds(300))
            check("⌘W: a console with an open transaction asks, and Cancel keeps it", asked != nil && wc.tabContents.count == count
                  && tab.runner.hasChanges, "asked \(asked ?? "nil"), \(wc.tabContents.count) tabs")
            QueryTab.transactionAnswerOverride = { _ in .rollback }
            let t = await closeWithCommandW(wc, tab)
            check("⌘W: Rollback closes it", t != nil && wc.tabContents.count == count - 1, ms(t))
            QueryTab.transactionAnswerOverride = nil
        } else {
            check("⌘W: open a console for the transaction", false)
        }
        check("⌘W: no tab left over", wc.tabContents.count == base, "\(wc.tabContents.count) vs \(base)")
    }

    // MARK: The tree's context menu

    private static func titles(_ items: [NSMenuItem]) -> [String] { items.map { $0.isSeparatorItem ? "—" : $0.title } }

    private static func sub(_ items: [NSMenuItem], _ title: String) -> [String] {
        titles(items.first { $0.title == title }?.submenu?.items ?? [])
    }

    private static func treeMenuChecks(_ wc: WorkspaceWindowController, services: AppServices, remembered: ConnectionProfile,
                                       dev: LiveConnection, prod: LiveConnection, orders: TableSummary) async {
        // Pure helpers.
        check("URL parse", ConnectionURL.parse("mysql://alice@db.example.com:3307/shop")
              == .init(user: "alice", host: "db.example.com", port: 3307, database: "shop")
              && ConnectionURL.parse("mysql://bob@h/")?.port == 3306 && ConnectionURL.parse("http://x") == nil)
        if let s = try? await dev.session.schema.structure(database: "dataarm_shop", table: "orders") {
            let sql = SQLGenerator.templates(for: s)
            check("SQL generator for orders", sql.contains("CREATE TABLE `orders`") && sql.contains("FROM `dataarm_shop`.`orders`")
                  && sql.contains("INSERT INTO `dataarm_shop`.`orders` (`customer_id`") && sql.contains("WHERE `id` = ?")
                  && sql.contains("DELETE FROM `dataarm_shop`.`orders`"), String(sql.prefix(400)))
        } else {
            check("SQL generator for orders (structure read)", false)
        }
        var withPassword = dev.profile
        withPassword.user = "app"
        let dump = MysqldumpCommand.build(withPassword, database: "dataarm_shop", table: "orders")
        check("mysqldump line has no password", dump.contains("--user=app") && dump.contains(" -p ") && !dump.contains("--password")
              && !dump.contains("-pdataarm") && dump.hasSuffix("> dataarm_shop.orders.sql"), dump)

        // Menu shape per node kind (DataGrip's order, our extras, no dead stubs).
        let conn = titles(wc.treeMenuItems(for: .connection(dev.profile)))
        check("connection menu in DataGrip order", conn == ["Properties", "—", "New", "Copy/Paste", "Refresh", "Deactivate", "Reconnect", "—",
                                                            "Rename…", "Move", "Set Color", "Environment", "Read-Only", "—",
                                                            "Quick Documentation", "Navigation", "—", "SQL Scripts", "Diagrams", "Tools", "Import/Export", "—",
                                                            "Diagnostics", "—", "Remove Data Source…"], "\(conn)")
        check("no dead DataGrip stubs", !conn.contains { ["Compare Schema Structure", "Introspection Level", "DDL Mapping"].contains($0) })
        let devTable = wc.treeMenuItems(for: .table(dev.id, orders))
        check("table menu", titles(devTable) == ["New", "Modify Table…", "Copy/Paste", "Edit Data", "Refresh", "—", "Rename…", "—",
                                                 "Quick Documentation", "Navigation", "—", "SQL Scripts", "Object Actions", "Diagrams",
                                                 "Import/Export", "—", "Drop…"], "\(titles(devTable))")
        check("table Copy/Paste", sub(devTable, "Copy/Paste") == ["Copy Name", "Copy Qualified Name", "Copy DDL", "Copy SELECT"])
        check("table Object Actions on a writable connection", sub(devTable, "Object Actions") == ["Structure", "—", "Truncate…"],
              "\(sub(devTable, "Object Actions"))")
        if let prodOrders = prod.schema.tables.first(where: { $0.name == "orders" }) {
            let prodTable = wc.treeMenuItems(for: .table(prod.id, prodOrders))
            check("read-only: no Truncate, Drop or Rename", sub(prodTable, "Object Actions") == ["Structure"]
                  && !titles(prodTable).contains("Rename…") && !titles(prodTable).contains("Drop…")
                  && titles(prodTable).contains("Modify Table…") && titles(prodTable).contains("Edit Data"), "\(titles(prodTable))")
        }
        let db = titles(wc.treeMenuItems(for: .database(dev.id, "dataarm_shop")))
        check("database menu", db.contains("SQL Scripts") && !db.contains("Properties") && !db.contains("Remove Data Source…"), "\(db)")
        check("database New has Table…", sub(wc.treeMenuItems(for: .database(dev.id, "dataarm_shop")), "New").contains("Table…"))
        // SQL Scripts: exactly DataGrip's five items, at table, database and multi-selection level.
        let five = ["SQL Generator…", "—", "Request and Copy Original DDL", "Generate DDL to Clipboard", "Generate DDL to Query Console", "—", "Run SQL Script…"]
        check("SQL Scripts on a table", sub(devTable, "SQL Scripts") == five, "\(sub(devTable, "SQL Scripts"))")
        let dbItems = wc.treeMenuItems(for: .database(dev.id, "dataarm_shop"))
        check("SQL Scripts on a database", sub(dbItems, "SQL Scripts") == five, "\(sub(dbItems, "SQL Scripts"))")
        let customers = dev.schema.tables.first(where: { $0.name == "customers" })
        let picked: [TreeNode] = [.table(dev.id, orders)] + (customers.map { [.table(dev.id, $0)] } ?? [])
        let multi = wc.treeMenuItems(forSelection: picked)
        check("SQL Scripts on two tables", titles(multi) == ["SQL Scripts"] && sub(multi, "SQL Scripts") == five, "\(titles(multi))")
        let sectionItems = wc.treeMenuItems(for: .section(dev.id, "dataarm_shop", .tables))
        check("SQL Scripts on a tables folder", sub(sectionItems, "SQL Scripts") == five)
        let viewRow = dev.schema.tables.first(where: { $0.kind == .view })
        check("SQL Scripts on a view", viewRow.map { sub(wc.treeMenuItems(for: .table(dev.id, $0)), "SQL Scripts") == five } ?? false)
        if let prodOrders = prod.schema.tables.first(where: { $0.name == "orders" }) {
            let items = wc.treeMenuItems(for: .table(prod.id, prodOrders)).first { $0.title == "SQL Scripts" }?.submenu?.items ?? []
            check("SQL Scripts work on a read-only connection", !items.isEmpty && items.filter { !$0.isSeparatorItem }.allSatisfy(\.isEnabled))
        }
        let keys = (devTable.first { $0.title == "SQL Scripts" }?.submenu?.items ?? []).filter { !$0.isSeparatorItem }.map(\.keyEquivalent)
        check("SQL Scripts shortcuts", keys == ["g", "", "g", "b", ""], "\(keys)")
        // Original DDL: the server's own text, to a private pasteboard (never the user's clipboard).
        let pb = NSPasteboard(name: NSPasteboard.Name("dataarm.selftest.ddl"))
        if let created = try? await dev.session.schema.structure(database: "dataarm_shop", table: "orders").createStatement {
            _ = await wc.copyDDL([.table(dev.id, orders)], original: true, pasteboard: pb)
            check("Request and Copy Original DDL puts the server text on the pasteboard", pb.string(forType: .string) == created + ";\n",
                  String((pb.string(forType: .string) ?? "nil").prefix(120)))
        }
        // Generate DDL to Query Console: a new console holding the generated script, not run.
        let before = wc.tabSummaries(of: dev.id).count
        let opened = await wc.openDDLConsole([.table(dev.id, orders)])
        let expected = try? await DDLGenerator.script(for: .table(database: "dataarm_shop", name: "orders"),
                                                     options: DDLPreferences.load(for: .table(database: "dataarm_shop", name: "orders")),
                                                     reader: dev.session.schema)
        check("Generate DDL to Query Console opens one console with the generated script", opened != nil && opened == expected
              && wc.tabSummaries(of: dev.id).count == before + 1, "\(wc.tabSummaries(of: dev.id).count) tabs, was \(before)")
        let sheet = DDLSheet(scope: .database("dataarm_shop"), label: "dataarm_shop", templates: nil, reader: dev.session.schema) { _ in }
        sheet.startForScreenshot()
        _ = await wait(5) { sheet.previewText.contains("CREATE TABLE") }
        check("generator sheet previews the database script", sheet.previewText.contains("CREATE DATABASE IF NOT EXISTS `dataarm_shop`")
              && sheet.previewText.contains("CREATE TABLE IF NOT EXISTS `orders`"), String(sheet.previewText.prefix(200)))
        check("disconnected connection offers Connect", titles(wc.treeMenuItems(for: .connection(remembered))).contains("Connect"))

        // Rename, move, colour and environment are saved.
        wc.updateProfile(remembered.id) { $0.name = "renamed-local" }
        wc.updateProfile(remembered.id) { $0.group = "Team" }
        wc.updateProfile(remembered.id) { $0.color = .purple }
        wc.updateProfile(remembered.id) { $0.environment = .staging }
        try? await Task.sleep(for: .milliseconds(300))
        let reread = ConnectionStore(directory: services.options.storeDirectory!)
        _ = try? await reread.load()
        let saved = await reread.profile(id: remembered.id)
        check("rename, move, colour and environment persist", saved?.name == "renamed-local" && saved?.group == "Team"
              && saved?.color == .purple && saved?.environment == .staging, "\(String(describing: saved))")
        check("tree shows the moved, renamed connection", wc.sideTree.visibleRowTitles.contains { $0.hasPrefix("Team") })

        // Colour on a live connection reaches its tabs and the strip at once.
        wc.updateProfile(dev.id) { $0.color = .orange }
        check("colour applies to a live connection", wc.live[dev.id]?.profile.color == .orange && dev.context.profile.color == .orange)

        // Full screen: the header row must keep every control, visible and inside the window.
        if let t = prod.schema.tables.first(where: { $0.name == "customers" }) { wc.debugOpenTable(t, connection: prod.id) }
        try? await Task.sleep(for: .milliseconds(300))
        wc.debugSimulateFullScreen()
        let h = wc.debugHeader
        let hdrControls: [NSView] = [h.switcher, h.explorerButton, h.consolesButton, h.processButton, h.metricsButton,
                                     h.moreButton, h.searchButton, h.settingsButton] + h.badgeStack.arrangedSubviews
        let content = wc.window?.contentView
        let inside = hdrControls.allSatisfy { v in
            guard let content, v.window === wc.window, !v.isHiddenOrHasHiddenAncestor else { return false }
            return content.bounds.insetBy(dx: -1, dy: -1).contains(v.convert(v.bounds, to: content))
        }
        check("full screen: header controls and pills are in the window, shown and inside it", inside && h.badgeStack.arrangedSubviews.count >= 2
              && wc.window?.toolbar == nil && h.leadingInset == 12, "\(h.badgeStack.arrangedSubviews.count) pills, toolbar=\(String(describing: wc.window?.toolbar))")

        await ConnectionChangeSelfTest.run(services: services) { check($0, $1, $2) }
        await ImportSelfTest.run(services: services, wc: wc) { check($0, $1, $2) }
        await ConnectionMarksSelfTest.run { check($0, $1, $2) }

        // Quit cancels an open sheet first. The connection form has no cancel handler: this line used to crash.
        DataArmApplication.cancel(NSWindow(contentViewController: ConnectionFormController(model: ConnectionFormModel(profile: nil, groups: []))))
        check("quit with the connection form open does not crash", true)

        // A sheet pulls its window onto the screen: the person using this Mac must not see either.
        let host = NSWindow(), hostSheet = NSWindow()
        host.beginSheet(hostSheet, completionHandler: nil)
        try? await Task.sleep(for: .milliseconds(100))
        let shown = NSApp.windows.filter(\.isVisible)
        check("a test run shows no window and is never the active app", shown.contains(host) && !NSApp.isActive
              && shown.allSatisfy { $0.level.rawValue < Int(CGWindowLevelForKey(.desktopWindow)) }, "\(shown.map(\.level.rawValue))")
        host.endSheet(hostSheet)
    }
}
