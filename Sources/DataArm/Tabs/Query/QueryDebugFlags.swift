import AppKit
import DataArmCore

/// Hidden flags for looking at query tab states in screenshots. They act on the first query tab made
/// (normally the one `--open-query` opens):
///   --query-run                 run everything once the tab is up (⇧⌘↩)
///   --query-run-current         run the statement at the caret (⌘↩)
///   --query-caret <n>           put the caret at offset n first
///   --query-pin <n>             after the run, pin result n (0-based); --query-rerun then runs everything again
///   --query-select-result <n>   after the run, show result n (0-based)
///   --query-chart               show the result as a chart
///   --query-tab-menu <n>        print the right-click menu of result tab n
///   --query-panel scratchpads|history|favourites   show that page of the right sidebar (after the run, if any)
///   --query-star                star the current statement (shows the popover)
///   --query-confirm             show the risk sheet for the editor's statements as if the connection could write
///   --query-cancel-after <s>    press Stop after s seconds
///   --query-sort <column>       click that column's header after the run
///   --query-filter <c>:<op>:<v> filter column c of the result in memory (op is a GridFilterOperator name)
///   --query-search <text>       search the result's columns
///   --query-column-popover <c>  open column c's popover
///   --query-manual              switch the console to Manual transactions before running
///   --query-output              show the Output tab after the run
///   --query-explain             Explain Plan the statement at the caret instead of running
///   --query-explain-analyze     Explain Analyze instead (no confirmation); --query-plan-mode diagram|tree|raw, --query-plan-select <node id>
///   --query-export              open the export sheet with the result's export choices
///   --query-seed-tree           consoles on every connection, a few favourites (store dir only)
///   --query-tree-expand         expand the whole consoles tree and select the first console
///   --console-ui history|compare|menu|menu-connection|format   console file features: Local History sheet, Compare With,
///                               the tree's right-click menus (a pop-up may not be captured), a console before and after Reformat
///   --query-prod <sql>          also open a console with <sql> on the production test connection and run it
@MainActor
enum QueryDebugFlags {
    private static var args: [String] { CommandLine.arguments }
    private static func value(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var isRequested: Bool { args.contains { $0.hasPrefix("--query-") || $0 == "--console-ui" } }

    static func apply(to tab: QueryTab) {
        Task { @MainActor in
            // Let the window show the tab and lay it out.
            try? await Task.sleep(for: .milliseconds(500))
            if let n = value("--query-caret").flatMap(Int.init) {
                tab.editor.selectedRange = NSRange(location: n, length: 0)
            }
            let wc = tab.root.window?.windowController as? WorkspaceWindowController
            if args.contains("--query-seed-tree"), let wc { await seed(wc) }
            if args.contains("--query-manual") { await tab.setManual(true) }
            if args.contains("--query-explain") || args.contains("--query-explain-analyze") {
                let analyze = args.contains("--query-explain-analyze")
                // The confirmation sheet is skipped in screenshots; the answer is Yes.
                if analyze { QueryTab.transactionAnswerOverride = { _ in .commit } }
                tab.explain(analyze: analyze)
                _ = await tab.runTask?.value
                _ = await tab.planClassicTask?.value
                if let m = value("--query-plan-mode"), let mode = ["diagram": PlanView.Mode.diagram, "tree": .tree, "raw": .raw][m] { tab.planView.apply(mode) }
                if let n = value("--query-plan-select").flatMap(Int.init) { tab.planView.select(nodeID: n) }
            }
            if args.contains("--query-run") || args.contains("--query-run-current") {
                tab.run(args.contains("--query-run") ? .all : .current)
                if let s = value("--query-cancel-after").flatMap(Double.init) {
                    try? await Task.sleep(for: .seconds(s))
                    tab.cancelRun()
                }
                _ = await tab.runTask?.value
                if let n = value("--query-pin").flatMap(Int.init) { tab.togglePin(n) }
                if args.contains("--query-rerun") {
                    tab.run(.all)
                    _ = await tab.runTask?.value
                }
                if let n = value("--query-select-result").flatMap(Int.init) { tab.showResult(n) }
                if args.contains("--query-chart") { tab.setChart(true) }
                if let n = value("--query-tab-menu").flatMap(Int.init) {
                    print("tab menu:", tab.strip.menuItems(for: .item(n)).map { $0.isSeparatorItem ? "-" : $0.title })
                    print("format menu:", tab.toolbar.formatMenu().items.map { $0.isSeparatorItem ? "-" : $0.title })
                    print("view menu:", tab.viewMenu().items.map { $0.isSeparatorItem ? "-" : $0.title })
                    print("settings menu:", tab.settingsMenu().items.map { $0.isSeparatorItem ? "-" : $0.title })
                    fflush(stdout)
                }
                if let c = value("--query-sort").flatMap(Int.init) {
                    tab.grid(tab.grid, didClickHeaderOf: c)
                    await tab.pendingSort?.value
                }
                if let spec = value("--query-filter") {
                    let parts = spec.split(separator: ":", maxSplits: 2).map(String.init)
                    if parts.count >= 2, let c = Int(parts[0]), let op = GridFilterOperator(rawValue: parts[1]) {
                        tab.grid(tab.grid, applyFilter: GridColumnFilter(op: op, value: parts.count > 2 ? parts[2] : ""), forColumn: c)
                        await tab.pendingSort?.value
                    }
                }
                if let text = value("--query-search") {
                    tab.showResultSearch()
                    tab.filterStrip.searchText = text
                    tab.filterStrip.onSearch?(text)
                    try? await Task.sleep(for: .milliseconds(300))
                    await tab.pendingSort?.value
                }
                if let c = value("--query-column-popover").flatMap(Int.init) {
                    tab.grid.showColumnPopover(column: c)
                }
                if args.contains("--query-output") { tab.showOutput() }
                if args.contains("--query-export") { tab.exportResults(nil) }
            }
            if let sql = value("--query-prod"), let wc {
                for _ in 0..<50 where !wc.connectedConnections.contains(where: { $0.profile.environment == .production }) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if let prod = wc.connectedConnections.first(where: { $0.profile.environment == .production }) {
                    wc.debugOpenQueryTab(sql, connection: prod.id)
                    try? await Task.sleep(for: .milliseconds(300))
                    if let t = wc.activeQueryTab {
                        t.editor.selectedRange = NSRange(location: 0, length: 0)
                        t.run(.all)
                        _ = await t.runTask?.value
                    }
                }
            }
            if args.contains("--query-tree-expand"), let wc {
                wc.setPanelOpen(true)
                await wc.sidePanel.waitForLoad()
                try? await Task.sleep(for: .milliseconds(200))
                await wc.sidePanel.waitForLoad()
                wc.sidePanel.expandAllClicked()
                if let id = wc.activeQueryTab?.scratchpadID { wc.sidePanel.selectScratchpad(id) }
            }
            if let page = value("--query-panel"), let wc {
                let p: QuerySidePanel.Page = page == "favourites" ? .favourites : page == "history" ? .history : .scratchpads
                wc.setPanelOpen(true)
                wc.sidePanel.show(page: p)
                try? await Task.sleep(for: .milliseconds(150))
                await wc.sidePanel.waitForLoad()

            }
            if let kind = value("--console-ui"), let wc { await ConsoleUIDemo.run(kind, tab: tab, wc: wc) }
            if args.contains("--query-star") {
                tab.editor.focus()
                tab.toggleFavourite()
            }
            if args.contains("--query-confirm"), let window = tab.root.window {
                var profile = tab.context.profile
                profile.readOnly = false
                let statements = tab.editor.allStatements
                if case .confirm(let risky) = QuerySafety.evaluate(statements, profile: profile, rowEstimate: { db, t in
                    tab.cache.summary(of: t, in: db ?? tab.runner.database)?.estimatedRows
                }) {
                    _ = QueryRiskConfirm.present(risky, total: statements.count, profile: profile, on: window) { _ in }
                }
            }
        }
    }

    /// Consoles on each connection and a few favourites, so the tree has something in it.
    private static func seed(_ wc: WorkspaceWindowController) async {
        guard AppServices.shared?.options.storeDirectory != nil else { return }
        for _ in 0..<50 where wc.connectedConnections.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
        for l in wc.connectedConnections {
            let store = QueryStores.consoles(for: l.id)
            let texts = l.profile.environment == .production
                ? ["SELECT status, COUNT(*) FROM orders GROUP BY status;", "SELECT * FROM customers WHERE country = 'DE';"]
                : ["SELECT o.id, o.status FROM orders o WHERE o.status = 'CANCELLED';", "UPDATE products SET price = price * 1.1 WHERE id = 7;"]
            if await store.all().count < 3 {
                for t in texts { _ = await store.create(text: t, database: "dataarm_shop", isOpen: false) }
            }
        }
        let saved = QueryStores.savedQueries
        if ((try? await saved.all()) ?? []).isEmpty, let id = wc.activeConnectionID {
            _ = try? await saved.add(name: "Paid orders today", sql: "SELECT * FROM orders WHERE status = 'PAID' AND placed_at >= CURDATE();",
                                     folder: "Reports", connectionID: id)
            _ = try? await saved.add(name: "Slow queries", sql: "SELECT * FROM sys.statement_analysis ORDER BY avg_latency DESC LIMIT 20;",
                                     folder: nil, connectionID: nil)
            _ = try? await saved.add(name: "Top customers", sql: "SELECT customer_id, COUNT(*) FROM orders GROUP BY customer_id ORDER BY 2 DESC LIMIT 10;",
                                     folder: "Reports", connectionID: id)
        }
        QuerySidePanel.postSavedChange()
        for l in wc.connectedConnections { NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: l.id) }
    }
}
