import AppKit
import DataArmCore

/// `--selftest-query`: drives the query tab against the Docker database (127.0.0.1:33306) and prints
/// PASS / FAIL lines, then exits. Never comes to the front. Writes only to its own scratch table and a
/// temporary store folder.
@MainActor
enum QuerySelfTest {
    private static var failures = 0
    private static var total = 0

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let ok = await runAll()
            print(ok ? "query selftest: all \(total) checks passed" : "query selftest: \(failures) of \(total) failed")
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        app.run()
    }

    static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok {
            print("PASS \(name)")
        } else {
            failures += 1
            let d = detail()
            print("FAIL \(name)" + (d.isEmpty ? "" : " — \(d)"))
        }
        fflush(stdout)
    }

    static func info(_ s: String) {
        print("     \(s)")
        fflush(stdout)
    }

    private static func ms(_ d: Duration) -> Double { QueryFormat.seconds(d) * 1000 }

    static func wait(_ seconds: Double = 5, until condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private static func profile(_ env: ConnectionEnvironment = .local, readOnly: Bool = false) -> ConnectionProfile {
        ConnectionProfile(name: env == .production ? "shop-prod" : "Local Docker", environment: env,
                          host: "127.0.0.1", port: 33306, user: "root", database: "dataarm_shop", readOnly: readOnly)
    }

    private static func cellText(_ tab: QueryTab, _ index: Int = 0) -> String? {
        guard index < tab.items.count, case .rows(let r) = tab.items[index].outcome, let v = r.rows.first?.first else { return nil }
        if case .text(let s) = v { return s }
        return nil
    }

    /// Types `text` at the caret the way a key press does (undo, change callbacks).
    static func type(_ tab: QueryTab, _ text: String) {
        tab.editor.textView.insertText(text, replacementRange: tab.editor.selectedRange)
    }

    static func setText(_ tab: QueryTab, _ text: String, caret: Int = 0) {
        tab.editor.text = text
        tab.editor.selectedRange = NSRange(location: caret, length: 0)
        tab.marker.recheckAll()
    }

    private static func runAndWait(_ tab: QueryTab, _ scope: QueryScope) async -> QueryRunReport? {
        tab.run(scope)
        return await tab.runTask?.value
    }

    // MARK: All checks

    static func runAll() async -> Bool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-query-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        QueryStores.directoryOverride = dir
        QueryStores.trashOverride = dir.appendingPathComponent("Trash", isDirectory: true)
        QueryStores.preferencesOverride = AppPreferences(directory: dir)
        QueryStores.reset()

        let local = profile()
        let session = Session(profile: local, password: "dataarm")
        do { try await session.open() } catch {
            check("open the Docker database", false, error.dataArmMessage)
            return false
        }
        let scratch = "qtest_\(UInt32.random(in: 100_000...999_999))"
        let context = WorkspaceContext(session: session, profile: local, currentDatabase: "dataarm_shop")
        var opened: [QueryTab] = []
        context.openQueryHandler = { sql in
            if let t = QueryTabs.make(initialSQL: sql, context: context) as? QueryTab { opened.append(t) }
        }

        let tab = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        tab.root.frame = window.contentView!.bounds
        tab.root.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(tab.root)
        window.layoutIfNeeded()

        let only = ProcessInfo.processInfo.environment["DATAARM_QUERY_SELFTEST_ONLY"]
        if only == nil || only == "run" { await runChecks(tab, context: context, session: session, window: window) }
        if only == nil || only == "results" { await ResultToolbarSelfTest.checks(tab, context: context, window: window) }
        if only == nil || only == "data" { await dataChecks(tab, session: session, scratch: scratch) }
        if only == nil || only == "store" { await storeChecks(tab, context: context, opened: { opened }) }
        if only == nil || only == "files" { await consoleFileChecks(context: context, dir: dir) }
        if only == nil || only == "tree" { await treeChecks(context: context) }
        if only == nil || only == "tx" { await txChecks(context: context, scratch: scratch + "_tx") }
        if only == nil || only == "snapshot" { await snapshotChecks(context: context, scratch: scratch + "_snap") }
        if only == nil || only == "marks" { await markChecks(tab, window: window) }
        if only == nil || only == "workspace" { await workspaceChecks(session: session, profile: local, dir: dir) }
        if only == nil || only == "typing" { await typingNumbers(tab, window: window) }

        // Clean up the scratch table whatever happened.
        let cleanup = QueryRunner(session: session, profile: local, database: "dataarm_shop", history: nil)
        _ = await cleanup.run(StatementSplitter.split("DROP TABLE IF EXISTS \(scratch)"), askedBy: .person)
        await cleanup.close()
        _ = await tab.tabWillClose()
        await session.close()
        return failures == 0
    }

    // MARK: Running

    private static func runChecks(_ tab: QueryTab, context: WorkspaceContext, session: Session, window: NSWindow) async {
        let local = context.profile
        let history = QueryStores.history(for: context.profile.id)
        let before = await history.recent(limit: 10_000).count

        setText(tab, "SELECT 1 AS a;\nSELECT 2 AS b;\nSELECT 3 AS c;", caret: 18)
        var r = await runAndWait(tab, .current)
        check("run one: ⌘↩ runs the statement at the caret", tab.items.count == 1 && cellText(tab) == "2",
              "items \(tab.items.count), value \(cellText(tab) ?? "nil")")
        check("run one: tabs are Output and Result 1, the result on screen", tab.strip.titles == ["Output", "Result 1"]
              && tab.strip.selectedTitle == "Result 1" && !tab.infoBar.isHidden, "\(tab.strip.titles)")

        let ns = tab.editor.text as NSString
        tab.editor.selectedRange = ns.range(of: "SELECT 3 AS c")
        r = await runAndWait(tab, .current)
        check("run selection: ⌘↩ with a selection runs the selection", tab.items.count == 1 && cellText(tab) == "3")

        tab.editor.selectedRange = NSRange(location: 0, length: 0)
        r = await runAndWait(tab, .all)
        check("run all: three results", tab.items.count == 3 && r?.failedAt == nil, "items \(tab.items.count)")
        check("run all: Output, Result 1, Result 2, Result 3", tab.strip.titles == ["Output", "Result 1", "Result 2", "Result 3"],
              "\(tab.strip.titles)")
        tab.showResult(0)
        check("strip switching shows result 1", tab.selectedIndex == 0 && cellText(tab, 0) == "1")

        // Error stops a script and is marked where it is.
        setText(tab, "SELECT 1;\nSELECT * FROM no_such_table_q;\nSELECT 3;\nSELECT 4;")
        r = await runAndWait(tab, .all)
        check("error stops the script", r?.failedAt == 1 && tab.items.count == 2,
              "failedAt \(String(describing: r?.failedAt)), items \(tab.items.count)")
        check("failure line", r?.failureLine == "Statement 2 of 4 failed; 3–4 not run.", r?.failureLine ?? "nil")
        check("an error shows Output with the error in red", tab.isShowingOutput && tab.strip.selectedTitle == "Output"
              && tab.output.entries.last?.summary.contains("no_such_table_q") == true)
        let want = (tab.editor.text as NSString).range(of: "no_such_table_q")
        let marked = await wait(3) { tab.editor.textView.errorMarks.contains { $0.source == SyntaxMarker.Source.run } }
        let runMark = tab.editor.textView.errorMarks.first { $0.source == SyntaxMarker.Source.run }
        check("error is marked on the unknown table name", marked && runMark?.range == want,
              "mark \(String(describing: runMark?.range)), want \(want)")
        let afterError = await history.recent(limit: 10_000).count

        // Cancel.
        setText(tab, "SELECT SLEEP(30);")
        tab.editor.window?.makeFirstResponder(tab.editor.textView)
        tab.run(.current)
        try? await Task.sleep(for: .milliseconds(400))
        check("toolbar: Stop is on and Run is off but in place while a statement runs",
              tab.bar.stopButton.isEnabled && !tab.bar.runButton.isEnabled && !tab.bar.runButton.isHidden)
        check("toolbar: Stop is red while running", tab.bar.stopButton.contentTintColor == .systemRed)
        tab.bar.layoutSubtreeIfNeeded()
        check("toolbar: elapsed time ticks beside Stop", tab.bar.elapsedText != "" && tab.bar.stopFrameMaxX <= tab.bar.elapsedFrameMinX + 8)
        check("toolbar: focus stays in the editor while running", tab.editor.window?.firstResponder === tab.editor.textView)
        let t0 = ContinuousClock.now
        tab.cancelRun()
        r = await tab.runTask?.value
        let cancelMs = ms(ContinuousClock.now - t0)
        var cancelled = false
        if let item = tab.items.first, case .cancelled = item.outcome { cancelled = true }
        check("cancel SLEEP(30) returns in under 1.5 s", cancelMs < 1500 && r?.cancelled == true && cancelled,
              String(format: "%.0f ms, cancelled %@", cancelMs, String(describing: r?.cancelled)))
        info(String(format: "cancel took %.0f ms", cancelMs))
        setText(tab, "SELECT 42;")
        _ = await runAndWait(tab, .current)
        check("the connection works after a cancel", cellText(tab) == "42")
        let bar = tab.bar
        bar.layoutSubtreeIfNeeded()
        let buttons = [bar.runButton, bar.runAllButton, bar.explainButton, bar.historyButton, bar.reformatButton, bar.moreButton,
                       bar.layoutButton, bar.stopButton, bar.starButton, bar.exportButton]
        let tips = buttons.map { $0.toolTip ?? "" }
        let barMid = bar.convert(bar.bounds, to: tab.root).midY, editorMid = tab.editor.convert(tab.editor.bounds, to: tab.root).midY
        check("toolbar: sits above the editor", tab.root.isFlipped ? barMid < editorMid : barMid > editorMid, "\(barMid) vs \(editorMid)")
        check("toolbar: Run is the left-most control and green", buttons.allSatisfy { $0 === bar.runButton || bar.runButton.convert(bar.runButton.bounds, to: bar).minX < $0.convert($0.bounds, to: bar).minX }
              && bar.runButton.contentTintColor == .systemGreen)
        check("toolbar: Stop is off when idle", !bar.stopButton.isEnabled && (bar.stopButton.toolTip ?? "").contains("nothing is running"))
        check("toolbar: every control has a tooltip", !tips.contains(""), tips.joined(separator: " | "))
        check("toolbar: Tx, schema chooser, star, Export and Settings are there", !bar.txButton.isHidden && !bar.databaseButton.isHidden
              && !bar.starButton.isHidden && !bar.exportButton.isHidden && !bar.moreButton.isHidden)
        check("toolbar: focus is still in the editor after a run", tab.editor.window?.firstResponder === tab.editor.textView)
        bar.layoutButton.performClick(nil)
        check("toolbar: Hide results gives the editor the full height", !bar.resultsShown && tab.editor.frame.height > 400)
        bar.layoutButton.performClick(nil)
        check("toolbar: Show results brings them back", bar.resultsShown)

        let after = await history.recent(limit: 10_000).count
        // 1 + 1 + 3 + 2 (script stopped at its 2nd) + 1 cancelled + 1 = 9
        check("history: one entry per sent statement", after - before == 9 && afterError - before == 7,
              "added \(after - before), \(afterError - before) before the cancel")
        let newest = await history.recent(limit: 1).first
        check("history entry has sql, rows and database", newest?.sql == "SELECT 42" && newest?.rowCount == 1
              && newest?.database == "dataarm_shop", String(describing: newest))

        // Read-only.
        var ro = profile(readOnly: true)
        ro.id = context.profile.id
        let roSession = Session(profile: ro, password: "dataarm")
        try? await roSession.open()
        let roContext = WorkspaceContext(session: roSession, profile: ro, currentDatabase: "dataarm_shop")
        let roTab = QueryTabs.make(initialSQL: "", context: roContext) as! QueryTab
        setText(roTab, "UPDATE orders SET quantity = quantity WHERE id = 1;")
        let roBefore = await history.recent(limit: 10_000).count
        roTab.run(.current)
        check("read-only: UPDATE is not sent", roTab.runTask == nil && roTab.runner.connection == nil && roTab.isShowingOutput)
        check("read-only: the statement is marked", roTab.editor.textView.errorMarks.contains { $0.source == SyntaxMarker.Source.run })
        let roReport = await roTab.runner.run(StatementSplitter.split("DELETE FROM orders WHERE id = -1"), askedBy: .person)
        check("read-only: the runner refuses too", !roReport.blocked.isEmpty && roTab.runner.connection == nil)
        setText(roTab, "SELECT COUNT(*) FROM products;")
        _ = await runAndWait(roTab, .current)
        check("read-only: SELECT still runs", cellText(roTab) == "200", cellText(roTab) ?? "nil")
        let roAfter = await history.recent(limit: 10_000).count
        check("read-only: nothing logged for the blocked statement", roAfter - roBefore == 1, "added \(roAfter - roBefore)")
        _ = await roTab.tabWillClose()
        await roSession.close()

        // Risk.
        let del = StatementSplitter.split("DELETE FROM orders")
        if case .confirm(let risky) = QuerySafety.evaluate(del, profile: local, rowEstimate: { _, _ in 300_000 }) {
            check("risk: DELETE without WHERE asks", risky.count == 1 && risky[0].effect.contains("every row in orders"), risky[0].effect)
        } else {
            check("risk: DELETE without WHERE asks", false)
        }
        let upd = StatementSplitter.split("SELECT 1; UPDATE orders SET quantity = 2 WHERE id = 1")
        check("risk: plain UPDATE on local does not ask", QuerySafety.evaluate(upd, profile: local) == .allowed)
        if case .confirm(let risky) = QuerySafety.evaluate(upd, profile: profile(.production)) {
            check("risk: plain UPDATE on production asks", risky.map(\.number) == [2])
            let alert = QueryRiskConfirm.makeAlert(risky, total: 2, profile: profile(.production))
            check("risk: production confirm has Cancel as the default button",
                  alert.buttons.first?.title == "Cancel" && alert.buttons.first?.keyEquivalent == "\r"
                  && alert.messageText.contains("shop-prod"), alert.messageText)
        } else {
            check("risk: plain UPDATE on production asks", false)
        }
        let script = StatementSplitter.split("TRUNCATE orders; DROP TABLE customers; SELECT 1")
        if case .confirm(let risky) = QuerySafety.evaluate(script, profile: local) {
            check("risk: one confirm lists every risky statement", risky.map(\.number) == [1, 2])
        } else {
            check("risk: one confirm lists every risky statement", false)
        }
        _ = window
    }

    // MARK: Data

    private static func dataChecks(_ tab: QueryTab, session: Session, scratch: String) async {
        // 50,000-row limit.
        setText(tab, "SELECT * FROM orders;")
        let t0 = ContinuousClock.now
        let r = await runAndWait(tab, .current)
        let total = ms(ContinuousClock.now - t0)
        var rows = 0
        var hit = false
        var serverMs = 0.0
        if let item = tab.items.first, case .rows(let res) = item.outcome {
            rows = res.rows.count
            hit = res.hitRowLimit
            serverMs = ms(res.duration)
        }
        check("50k limit: stops at 50,000 rows and says so", rows == 50_000 && hit && r?.failedAt == nil, "rows \(rows), hit \(hit)")
        check("50k limit: banner shown", !tab.banner.isHidden)
        check("one result from one table is named after it, info line says first 50,000 rows",
              tab.strip.titles == ["Output", "dataarm_shop.orders"] && tab.infoBar.text.hasPrefix("first 50,000 rows · execution"), "\(tab.strip.titles) \(tab.infoBar.text)")
        // Main-thread cost of handing 50,000 rows to the grid and drawing it.
        let t1 = ContinuousClock.now
        tab.showResult(0)
        tab.root.window?.displayIfNeeded()
        let showMs = ms(ContinuousClock.now - t1)
        info(String(format: "50k result: run %.0f ms (server and reading %.0f ms), show + draw on main %.1f ms", total, serverMs, showMs))
        check("50k result: show and draw under 50 ms on the main thread", showMs < 50, String(format: "%.1f ms", showMs))

        // Export scopes.
        let limited = tab.exportChoices().map(\.title)
        check("export: the whole result is the default when the limit was hit", limited.first == "Whole result"
              && limited.contains("Loaded rows (50,000)"), "\(limited)")
        tab.grid.selectRows(from: 1, to: 4)
        let withSelection = tab.exportChoices()
        var selectedRows = -1
        if case .rows(_, let rows, _)? = withSelection.first(where: { $0.title.hasPrefix("Selected rows") })?.kind { selectedRows = rows.count }
        check("export: selected rows are offered", selectedRows == 4, "\(withSelection.map(\.title))")

        // Numeric sort, NULLs last.
        if let src = tab.gridSource, let idCol = src.result.columns.firstIndex(where: { $0.name == "id" }) {
            tab.grid(tab.grid, didClickHeaderOf: idCol)
            tab.grid(tab.grid, didClickHeaderOf: idCol)
            await tab.pendingSort?.value
            let first = src.gridCell(row: 0, column: idCol)
            let second = src.gridCell(row: 1, column: idCol)
            var ok = false
            if case .text(let a) = first, case .text(let b) = second, let x = Int(a), let y = Int(b) { ok = x > y }
            check("sort: header click sorts numbers descending", ok && tab.grid.sortColumn == idCol && !tab.grid.sortAscending)
        } else {
            check("sort: header click sorts numbers descending", false, "no grid")
        }
        let order = ResultGridSource.sortedOrder(rows: [[.text("10")], [.null], [.text("9")], [.text("100")]], column: 0,
                                                 ascending: true, numeric: true)
        check("sort: numeric-aware with NULL last", order == [2, 0, 3, 1], "\(order)")

        let sorted = tab.exportChoices().map(\.title)
        check("export: as shown vs all loaded once sorted", sorted.contains("Loaded rows as shown (50,000)")
              && sorted.contains("All loaded rows (50,000)"), "\(sorted)")

        // Column popover filters, search and top values on the loaded rows.
        ResultFilteringSelfTest.pure { check($0, $1, $2) }
        await ResultFilteringSelfTest.throughTab(tab) { check($0, $1, $2) }

        // Schema cache follows DDL.
        let cache = tab.cache
        let runner = QueryRunner(session: session, profile: tab.context.profile, database: "dataarm_shop", history: nil)
        _ = await runner.run(StatementSplitter.split("CREATE TABLE \(scratch) (id INT PRIMARY KEY)"), askedBy: .person)
        cache.invalidate()
        await cache.waitUntilIdle()
        cache.ensureLoaded("dataarm_shop")
        await cache.waitUntilIdle()
        check("schema cache: new table", cache.columns(of: scratch, in: "dataarm_shop").map(\.name) == ["id"],
              "\(cache.columns(of: scratch, in: "dataarm_shop").map(\.name))")
        _ = await runner.run(StatementSplitter.split("ALTER TABLE \(scratch) ADD COLUMN added_by_alter INT"), askedBy: .person)
        cache.invalidate()
        await cache.waitUntilIdle()
        check("schema cache: column added by ALTER appears after refresh",
              cache.columns(of: scratch, in: "dataarm_shop").map(\.name).contains("added_by_alter"))
        // DDL run from the tab refreshes on its own.
        setText(tab, "ALTER TABLE \(scratch) ADD COLUMN from_the_tab INT;")
        let ddl = await runAndWait(tab, .current)
        await cache.waitUntilIdle()
        check("schema cache: DDL from the tab refreshes it", ddl?.changedSchema == true
              && cache.columns(of: scratch, in: "dataarm_shop").map(\.name).contains("from_the_tab"))
        let t2 = ContinuousClock.now
        for _ in 0..<1000 { _ = tab.editor.completionSource?.columns(of: "orders", in: nil) }
        info(String(format: "completion lookup: %.1f µs per call", ms(ContinuousClock.now - t2)))
        await runner.close()

        // USE moves the tab.
        setText(tab, "USE information_schema;")
        let use = await runAndWait(tab, .current)
        check("USE moves the tab's database", use?.newDatabase == "information_schema" && tab.runner.database == "information_schema")
        setText(tab, "USE dataarm_shop;")
        _ = await runAndWait(tab, .current)
    }

    // MARK: Favourites and drafts

    private static func storeChecks(_ tab: QueryTab, context: WorkspaceContext, opened: () -> [QueryTab]) async {
        let saved = QueryStores.savedQueries
        let sql = "SELECT id, status FROM orders WHERE status = 'paid'"
        let id = context.profile.id
        let added = await tab.toggleFavourite(sql: sql, showPopover: false)
        let isSaved = (try? await saved.isSaved(sql: sql + ";", connectionID: id)) ?? false
        check("favourites: star adds", added && isSaved)
        let removed = await tab.toggleFavourite(sql: sql, showPopover: false)
        let stillSaved = (try? await saved.isSaved(sql: sql, connectionID: id)) ?? true
        check("favourites: star again removes", !removed && !stillSaved)

        // Consoles: DataGrip names, per connection.
        let pads = QueryStores.consoles(for: id)
        try? await Task.sleep(for: .milliseconds(100))
        check("console: first console is console.sql", tab.consoleName == "console.sql", tab.consoleName)
        check("console: tab title is name [connection]", tab.tabTitle == "console.sql [Local Docker]", tab.tabTitle)
        setText(tab, "")
        type(tab, "SELECT status, COUNT(*) FROM orders GROUP BY status")
        await tab.saveNow()
        var all = await pads.all()
        check("console: typed text is kept", all.contains { $0.id == tab.scratchpadID && $0.text.hasPrefix("SELECT status") && $0.isOpen })
        check("console: the name never follows the text", tab.consoleName == "console.sql", tab.consoleName)
        // Earlier checks may have opened consoles on this connection too, so the numbers are relative.
        let want = QueryTabs.nextName(for: id)
        let second = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        let third = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        let n1 = ConsoleNaming.number(of: second.consoleName) ?? -1, n2 = ConsoleNaming.number(of: third.consoleName) ?? -1
        check("console: next ones are console_N.sql, lowest free first", second.consoleName == want && n1 >= 1 && n2 == n1 + 1,
              "\(second.consoleName), \(third.consoleName)")
        try? await Task.sleep(for: .milliseconds(150))
        check("console: a new console is kept at once, even empty", (await pads.all()).contains { $0.id == second.scratchpadID })
        var other = context.profile
        other.id = UUID()
        other.name = "orders-dev"
        let otherContext = WorkspaceContext(session: context.session, profile: other, currentDatabase: "dataarm_shop")
        otherContext.openQueryHandler = { (_: String?) in }
        let otherTab = QueryTabs.make(initialSQL: "", context: otherContext) as! QueryTab
        check("console: numbering is per connection", otherTab.consoleName == "console.sql"
              && otherTab.tabTitle == "console.sql [orders-dev]", otherTab.tabTitle)
        check("console: lowest free number", ConsoleNaming.next(taken: ["console.sql", "console_2.sql"]) == "console_1.sql"
              && ConsoleNaming.next(taken: ["orders.sql"]) == "console.sql" && ConsoleNaming.next(taken: []) == "console.sql")
        check("console: rename keeps the .sql suffix", ConsoleNaming.withSuffix("orders by status") == "orders by status.sql"
              && ConsoleNaming.withSuffix("x.sql") == "x.sql" && ConsoleNaming.withSuffix("y.SQL ") == "y.sql"
              && ConsoleNaming.withSuffix("  ") == nil)
        QueryTabs.renamed(second.scratchpadID, to: "refunds.sql")
        check("console: rename reaches the tab", second.tabTitle == "refunds.sql [Local Docker]", second.tabTitle)

        // Closing the tab keeps it, closed, even when empty.
        third.tabDidClose()
        tab.tabDidClose()
        _ = await wait(1) { false }
        all = await pads.all()
        check("console: closing its tab keeps it", all.contains { $0.id == tab.scratchpadID && !$0.isOpen }
              && all.contains { $0.id == third.scratchpadID && !$0.isOpen })
        QueryTabs.restoreScratchpads(context: context)
        try? await Task.sleep(for: .milliseconds(300))
        check("console: a closed one is not reopened at connect", !opened().contains { $0.scratchpadID == tab.scratchpadID })
        await QueryTabs.openScratchpad(tab.scratchpadID, context: context)
        let back = opened().first { $0.scratchpadID == tab.scratchpadID }
        check("console: opening it from the tree brings text and name back",
              back?.editor.text.hasPrefix("SELECT status") == true && back?.consoleName == "console.sql", back?.consoleName ?? "nil")

        // Deleting from the tree removes it.
        let panel = QuerySidePanel(connectionID: id, history: QueryStores.history(for: id), saved: saved, scratchpads: pads)
        var closedTab: UUID?
        panel.onDeletedScratchpad = { closedTab = $0 }
        panel.deleteScratchpad(tab.scratchpadID, connection: id)
        _ = await wait(2) { closedTab != nil }
        try? await Task.sleep(for: .milliseconds(100))
        let stillThere = await pads.all().contains { $0.id == tab.scratchpadID }
        check("console: delete removes it and closes its tab", closedTab == tab.scratchpadID && !stillThere)
        back?.forgetScratchpad()
        back?.tabDidClose()
        let fourth = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        check("console: a deleted name is free again", fourth.consoleName == "console.sql", fourth.consoleName)

        // A console of a connection that is not connected: shown at once, runs nothing until attached.
        var cold = context.profile
        cold.id = UUID()
        cold.name = "cold-dev"
        let coldPad = await QueryStores.consoles(for: cold.id).create(text: "SELECT 7", database: "dataarm_shop", isOpen: false)
        if let waiting = await QueryTabs.makePending(console: coldPad.id, profile: cold) {
            setText(waiting, "SELECT 7")
            waiting.run(.current)
            check("not connected: the console shows its text and runs nothing", waiting.isPending && waiting.runTask == nil
                  && waiting.editor.text == "SELECT 7" && !waiting.bar.runButton.isEnabled)
            let liveContext = WorkspaceContext(session: context.session, profile: cold, currentDatabase: "dataarm_shop")
            liveContext.openQueryHandler = { (_: String?) in }
            QueryTabs.restoreScratchpads(context: liveContext)
            waiting.run(.current)
            _ = await waiting.runTask?.value
            check("not connected: once connected it attaches and runs there", !waiting.isPending
                  && waiting.runner.session === context.session && cellText(waiting) == "7", cellText(waiting) ?? "nil")
            _ = await waiting.tabWillClose()
        } else {
            check("not connected: the console shows its text and runs nothing", false, "no tab")
        }

        // Old scratchpads (and older drafts) become consoles without losing text.
        let oldID = UUID()
        let legacy = QueryStores.baseDirectory.appendingPathComponent("Scratchpads", isDirectory: true)
        try? FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let oldJSON = """
        [{"id":"\(UUID().uuidString)","title":"Query 3","text":"SELECT 'old draft'","order":2,"updatedAt":"2026-11-01T10:00:00Z"},
         {"id":"\(UUID().uuidString)","title":"orders by status","text":"SELECT 2","order":1,"renamed":false,"isOpen":false,"updatedAt":"2026-11-01T10:00:00Z"},
         {"id":"\(UUID().uuidString)","title":"refunds","text":"SELECT 3","order":0,"renamed":true,"isOpen":true,"updatedAt":"2026-11-01T10:00:00Z"}]
        """
        let oldFile = legacy.appendingPathComponent("scratchpads-\(oldID.uuidString).json")
        try? Data(oldJSON.utf8).write(to: oldFile)
        let migrated = await QueryStores.consoles(for: oldID).all()
        let byText = Dictionary(migrated.map { ($0.text, $0.title) }, uniquingKeysWith: { a, _ in a })
        check("console: old scratchpads are migrated with their text", migrated.count == 3
              && byText["SELECT 3"] == "refunds.sql" && byText["SELECT 2"] == "console.sql" && byText["SELECT 'old draft'"] == "console_1.sql",
              "\(byText)")
        let migratedDir = QueryStores.consolesRoot(base: QueryStores.baseDirectory).appendingPathComponent(oldID.uuidString)
        let migratedFiles = ((try? FileManager.default.contentsOfDirectory(atPath: migratedDir.path)) ?? []).filter { $0.hasSuffix(".sql") }
        check("console: migration writes .sql files and removes the old one", Set(migratedFiles) == ["refunds.sql", "console.sql", "console_1.sql"]
              && !FileManager.default.fileExists(atPath: oldFile.path), "\(migratedFiles)")

        _ = await second.tabWillClose()
        _ = await third.tabWillClose()
        _ = await fourth.tabWillClose()
        _ = await otherTab.tabWillClose()
        for t in opened() { _ = await t.tabWillClose() }
    }

    // MARK: Schema chooser, transactions, Output, Explain

    private static func txChecks(context: WorkspaceContext, scratch: String) async {
        let session = context.session
        let tab = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        let other = QueryRunner(session: session, profile: context.profile, database: "dataarm_shop", history: nil)
        func otherValue() async -> String? {
            let r = await other.run(StatementSplitter.split("SELECT v FROM \(scratch) WHERE id = 1"), askedBy: .person)
            if case .rows(let res)? = r.items.first?.outcome, case .text(let t)? = res.rows.first?.first { return t }
            return nil
        }
        _ = await other.run(StatementSplitter.split("CREATE TABLE \(scratch) (id INT PRIMARY KEY, v INT); INSERT INTO \(scratch) VALUES (1, 1)"), askedBy: .person)

        // Schema chooser.
        tab.chooseDatabase("information_schema")
        _ = await wait(3) { tab.runner.database == "information_schema" && tab.bar.database == "information_schema" }
        setText(tab, "SELECT DATABASE();")
        _ = await runAndWait(tab, .current)
        let stored = await QueryStores.consoles(for: context.profile.id).get(tab.scratchpadID)?.database
        check("schema chooser runs USE and is remembered for the console", cellText(tab) == "information_schema"
              && stored == "information_schema", "\(cellText(tab) ?? "nil"), stored \(stored ?? "nil")")
        setText(tab, "USE dataarm_shop;")
        _ = await runAndWait(tab, .current)
        check("a typed USE moves the schema chooser", tab.bar.database == "dataarm_shop", tab.bar.database ?? "nil")

        // Defaults.
        var prod = context.profile
        prod.environment = .production
        var prodRO = prod
        prodRO.readOnly = true
        check("Tx default: writable production is Manual, read-only and local are Auto",
              QueryTab.defaultManual(for: prod) && !QueryTab.defaultManual(for: prodRO) && !QueryTab.defaultManual(for: context.profile)
              && !tab.runner.manualCommit)
        let prodTab = QueryTab(context: WorkspaceContext(session: session, profile: prod, currentDatabase: "dataarm_shop"),
                               pad: Scratchpad(title: "console.sql", text: "", order: 99))
        check("Tx: a production console starts in Manual with the red wash", prodTab.runner.manualCommit && prodTab.bar.isManual
              && prodTab.bar.isProduction)
        let roTab = QueryTab(context: WorkspaceContext(session: session, profile: prodRO, currentDatabase: "dataarm_shop"),
                             pad: Scratchpad(title: "console.sql", text: "", order: 98))
        check("Tx: read-only hides the Tx control", roTab.bar.txButton.isHidden && !roTab.runner.manualCommit)
        setText(roTab, "DELETE FROM orders WHERE id = -1;")
        roTab.run(.current)
        check("output: a read-only block is logged", roTab.output.count(.blocked) == 1)

        // Manual: invisible to another connection until Commit; gone after Rollback.
        await tab.setManual(true)
        setText(tab, "UPDATE \(scratch) SET v = 2 WHERE id = 1;")
        _ = await runAndWait(tab, .current)
        let before = await otherValue()
        check("Tx manual: the change is uncommitted", tab.runner.hasChanges && tab.hasUnsavedChanges
              && tab.bar.uncommittedText == "Uncommitted changes" && tab.bar.commitButton.isEnabled && before == "1",
              "other sees \(before ?? "nil")")
        await tab.endTransaction(commit: true)
        let afterCommit = await otherValue()
        check("Tx manual: Commit makes it visible", afterCommit == "2" && !tab.runner.hasChanges && tab.output.count(.transaction) == 1,
              afterCommit ?? "nil")
        setText(tab, "UPDATE \(scratch) SET v = 3 WHERE id = 1;")
        _ = await runAndWait(tab, .current)
        await tab.endTransaction(commit: false)
        setText(tab, "SELECT v FROM \(scratch) WHERE id = 1;")
        _ = await runAndWait(tab, .current)
        check("Tx manual: Rollback undoes it", cellText(tab) == "2", cellText(tab) ?? "nil")

        // DDL commits on its own; Output says so.
        setText(tab, "UPDATE \(scratch) SET v = 4 WHERE id = 1;\nALTER TABLE \(scratch) ADD COLUMN w INT;")
        _ = await runAndWait(tab, .all)
        let note = tab.output.entries.last?.notes.first ?? ""
        let afterDDL = await otherValue()
        check("Tx manual: DDL commits the open transaction and Output says so",
              note == "This statement committed the open transaction." && afterDDL == "4" && !tab.runner.hasChanges, "\(note), \(afterDDL ?? "nil")")

        // Closing with an open transaction asks Commit / Rollback / Cancel.
        setText(tab, "UPDATE \(scratch) SET v = 5 WHERE id = 1;")
        _ = await runAndWait(tab, .current)
        var asked: String?
        QueryTab.transactionAnswerOverride = { asked = $0; return .cancel }
        let closedOnCancel = await tab.tabWillClose()
        check("Tx: closing with changes asks Commit / Rollback / Cancel; Cancel keeps the tab",
              asked != nil && !closedOnCancel && QueryTab.transactionChoices.map(\.rawValue) == ["Commit", "Rollback", "Cancel"]
              && tab.runner.hasChanges)
        QueryTab.transactionAnswerOverride = { _ in .rollback }
        await tab.setManual(false)
        let afterAuto = await otherValue()
        check("Tx: switching to Auto asks, and Rollback leaves nothing committed", !tab.runner.manualCommit && afterAuto == "4",
              afterAuto ?? "nil")
        QueryTab.transactionAnswerOverride = nil

        // Output log.
        let okBefore = tab.output.count(.ok), errBefore = tab.output.count(.error)
        setText(tab, "SELECT CAST('abc' AS SIGNED) AS n;")
        _ = await runAndWait(tab, .current)
        let warned = tab.output.entries.last?.warnings.first
        let infoItem = tab.items.last
        check("warnings: an amber pill on the result", tab.infoBar.warningText == "1 warning", tab.infoBar.warningText ?? "nil")
        setText(tab, "SELECT nope FROM \(scratch);")
        _ = await runAndWait(tab, .current)
        let errLine = tab.output.entries.last.map { OutputView.lines(for: $0)[1].text } ?? ""
        check("output: success, write, error and warnings are logged", tab.output.count(.ok) == okBefore + 1
              && tab.output.count(.error) == errBefore + 1 && warned?.code == 1292 && errLine.contains("[1054]"), errLine)
        let okLine = tab.output.entries.first { $0.summary.contains("retrieved") }?.summary ?? ""
        let writeLine = tab.output.entries.first { $0.summary.contains("affected") }?.summary ?? ""
        check("output: summaries read like DataGrip's", okLine.contains("row retrieved in") && writeLine.hasPrefix("1 row affected in"),
              "\(okLine) / \(writeLine)")
        let outputView = tab.outputView, select = outputView.onSelectStatement
        var clicked: SQLStatement?
        outputView.onSelectStatement = { clicked = $0 }
        var link: Any?
        let logText = outputView.textView.textStorage!
        logText.enumerateAttribute(.link, in: NSRange(location: 0, length: logText.length)) { value, _, _ in link = value ?? link }
        let handled = link.map { outputView.textView(outputView.textView, clickedOnLink: $0, at: 0) } ?? false
        outputView.onSelectStatement = select
        check("output: clicking a statement selects it", handled && clicked?.text == tab.output.entries.last { $0.statement != nil }?.statement?.text,
              "\(String(describing: link)) \(clicked?.text ?? "nothing")")
        setText(tab, "SELECT SLEEP(5);")
        tab.run(.current)
        try? await Task.sleep(for: .milliseconds(300))
        tab.cancelRun()
        _ = await tab.runTask?.value
        check("output: a cancel is logged", tab.output.count(.cancelled) >= 1)

        // Info line.
        if var item = infoItem, case .rows(var r) = item.outcome {
            r.duration = .milliseconds(47)
            r.executionTime = .milliseconds(41)
            r.fetchTime = .milliseconds(6)
            r.bytesReceived = 18_400
            item.outcome = .rows(r)
            let full = ResultInfo.line(item)
            r.executionTime = nil
            r.fetchTime = nil
            r.bytesReceived = nil
            item.outcome = .rows(r)
            let plain = ResultInfo.line(item)
            check("info line: with and without timings", plain == "1 row · total 47 ms"
                  && full == "1 row · execution 41 ms · fetch 6 ms · total 47 ms · 18 KB", "\(plain) | \(full)")
        } else {
            check("info line: with and without timings", false, "no result")
        }

        // Explain.
        check("explain: only for statements that cannot change data", QueryTab.explainSQL(for: "SELECT 1", analyze: false) == "EXPLAIN FORMAT=JSON SELECT 1"
              && QueryTab.explainSQL(for: "UPDATE orders SET quantity = 1", analyze: false) == "EXPLAIN FORMAT=JSON UPDATE orders SET quantity = 1"
              && QueryTab.explainSQL(for: "DELETE FROM orders", analyze: true) == nil
              && QueryTab.explainSQL(for: "SELECT 1", analyze: true) == "EXPLAIN ANALYZE SELECT 1")
        setText(tab, "SELECT * FROM orders WHERE id = 5;")
        tab.explain(analyze: false)
        _ = await tab.runTask?.value
        check("explain: the plan shows as a result titled Plan", tab.items.last?.title == "Plan" && tab.gridSource != nil)
        await PlanSelfTest.run(tab: tab, roTab: roTab)

        _ = await other.run(StatementSplitter.split("DROP TABLE IF EXISTS \(scratch)"), askedBy: .person)
        await other.close()
        _ = await tab.tabWillClose()
        _ = await prodTab.tabWillClose()
        _ = await roTab.tabWillClose()
    }

    // MARK: Manual mode and snapshots

    /// A console in Manual mode must not read old data by accident, and must say so when reads are frozen or
    /// the connection was reopened.
    private static func snapshotChecks(context: WorkspaceContext, scratch: String) async {
        let session = context.session
        let history = QueryStores.history(for: context.profile.id)
        let other = QueryRunner(session: session, profile: context.profile, database: "dataarm_shop", history: nil)
        func otherRun(_ sql: String) async -> String? {
            let r = await other.run(StatementSplitter.split(sql), askedBy: .person)
            if case .rows(let res)? = r.items.first?.outcome, case .text(let t)? = res.rows.first?.first { return t }
            return nil
        }
        func shown(_ tab: QueryTab) -> String? { cellText(tab, tab.items.count - 1) }
        func runIn(_ tab: QueryTab, _ sql: String) async {
            setText(tab, sql)
            _ = await runAndWait(tab, .current)
        }
        let frozenPattern = #"^Inside an open transaction: reads show the data as it was at \d\d:\d\d:\d\d\. Commit or roll back to see newer rows\.$"#
        _ = await otherRun("CREATE TABLE \(scratch) (id INT PRIMARY KEY, v INT)")
        _ = await otherRun("INSERT INTO \(scratch) VALUES (1, 10)")

        let tab = QueryTabs.make(initialSQL: "", context: context) as! QueryTab
        await tab.setManual(true)

        // The bug: first read, another connection adds a row, second read.
        let historyBefore = await history.recent(limit: 10_000).count
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        let first = shown(tab)
        check("manual: a plain read leaves no transaction open and says nothing", !tab.runner.transactionOpen && !tab.bar.commitButton.isEnabled
              && tab.resultNotes.isHidden && tab.items.last?.notes.isEmpty == true, "open \(tab.runner.transactionOpen)")
        _ = await otherRun("INSERT INTO \(scratch) VALUES (2, 20)")
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        let second = shown(tab)
        info("manual fresh read: first \(first ?? "nil"), second \(second ?? "nil"); frozen would be 1 and 1")
        check("manual: the second read sees the row another connection added", first == "1" && second == "2", "\(first ?? "nil") then \(second ?? "nil")")
        let historyAfter = await history.recent(limit: 10_000).count
        check("manual: the quiet COMMIT is not in the history", historyAfter - historyBefore == 2, "added \(historyAfter - historyBefore)")
        let sqls = await history.recent(limit: 10).map(\.sql)
        check("manual: no COMMIT in the history or the Output", !sqls.contains { $0.uppercased().hasPrefix("COMMIT") }
              && !tab.output.entries.contains { $0.statement?.text.uppercased().hasPrefix("COMMIT") == true }, "\(sqls)")

        // A change makes reads stay inside the transaction; they see it, nobody else does, and the note says since when.
        await runIn(tab, "UPDATE \(scratch) SET v = 11 WHERE id = 1")
        await runIn(tab, "SELECT v FROM \(scratch) WHERE id = 1")
        let own = shown(tab)
        let theirs = await otherRun("SELECT v FROM \(scratch) WHERE id = 1")
        let note = tab.resultNotes.texts.first ?? ""
        let startedAt = tab.items.last?.startedAt ?? Date()
        check("pending: a read sees its own change, nobody else does", own == "11" && theirs == "10" && tab.runner.hasChanges, "\(own ?? "nil") / \(theirs ?? "nil")")
        check("pending: the frozen-reads line is on the result with the time of the first read",
              tab.resultNotes.texts == [ResultNotes.frozenReads(since: startedAt)] && note.range(of: frozenPattern, options: .regularExpression) != nil
              && !tab.resultNotes.isHidden, note)
        check("pending: the same line is in Output", tab.output.entries.last?.notes == [note])
        await tab.endTransaction(commit: false)
        await runIn(tab, "SELECT v FROM \(scratch) WHERE id = 1")
        check("pending: Rollback still undoes it", shown(tab) == "10" && !tab.runner.hasChanges, shown(tab) ?? "nil")

        // The person's own BEGIN keeps the snapshot until they end it.
        await runIn(tab, "BEGIN")
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        let inTx1 = shown(tab)
        let beginReadAt = tab.items.last?.startedAt ?? Date()
        _ = await otherRun("INSERT INTO \(scratch) VALUES (3, 30)")
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        let inTx2 = shown(tab)
        check("BEGIN: reads keep the snapshot and the line says since when", inTx1 == "2" && inTx2 == "2"
              && tab.resultNotes.texts == [ResultNotes.frozenReads(since: beginReadAt)] && tab.runner.transactionOpen,
              "\(inTx1 ?? "nil") \(inTx2 ?? "nil") \(tab.resultNotes.texts)")
        await runIn(tab, "COMMIT")
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        check("BEGIN: after COMMIT reads are current again and the line is gone", shown(tab) == "3" && tab.resultNotes.isHidden
              && !tab.runner.transactionOpen, shown(tab) ?? "nil")

        // A read that takes a lock keeps its transaction (the caller ends it).
        await runIn(tab, "SELECT * FROM \(scratch) WHERE id = 1 FOR UPDATE")
        check("locking read: the transaction stays open", tab.runner.transactionOpen)
        await tab.endTransaction(commit: false)

        // Reconnect: the server closes the idle connection; the next run says so, once, and stays in Manual mode.
        await runIn(tab, "SELECT 1")
        let conn = tab.runner.connection
        await conn?.setIdlePingAfter(.zero)
        if let id = await conn?.connectionID { _ = await otherRun("KILL \(id)") }
        try? await Task.sleep(for: .milliseconds(300))
        await runIn(tab, "SELECT @@autocommit")
        check("reconnect: the result carries the note", tab.resultNotes.texts == [ResultNotes.reconnected]
              && tab.output.entries.last?.notes == [ResultNotes.reconnected], "\(tab.resultNotes.texts)")
        check("reconnect: the note text", ResultNotes.reconnected == "The server had closed this console's idle connection, so DataArm reconnected. "
              + "Session settings (SET variables, temporary tables, locks) start fresh.")
        check("reconnect: the new connection is in Manual mode too", shown(tab) == "0", shown(tab) ?? "nil")
        await runIn(tab, "SELECT 2")
        check("reconnect: said once", tab.resultNotes.isHidden && tab.items.last?.notes.isEmpty == true)

        // An empty result is plain.
        await runIn(tab, "SELECT * FROM \(scratch) WHERE id < 0")
        let empty = tab.grid.emptyMessage
        check("empty result: says 0 rows, the connection, the database and the time",
              empty.range(of: #"^0 rows\nLocal Docker · dataarm_shop · \d+ ms$"#, options: .regularExpression) != nil
              && tab.infoBar.text.hasPrefix("0 rows ·"), "\(empty) | \(tab.infoBar.text)")
        if let item = tab.items.last {
            check("empty result: status line", ResultInfo.emptyLine(item, connection: "Local Docker").range(of: #"^0 rows · Local Docker · dataarm_shop · \d+ ms$"#, options: .regularExpression) != nil,
                  ResultInfo.emptyLine(item, connection: "Local Docker"))
        }
        await runIn(tab, "SELECT * FROM \(scratch) WHERE id = 1")
        check("empty result: a result with rows keeps the plain empty message", tab.grid.emptyMessage == "No rows")

        // Auto mode never shows the frozen line.
        await tab.setManual(false)
        await runIn(tab, "SELECT COUNT(*) FROM \(scratch)")
        check("auto: no note, nothing open", tab.resultNotes.isHidden && !tab.runner.transactionOpen)

        _ = await otherRun("DROP TABLE IF EXISTS \(scratch)")
        await other.close()
        _ = await tab.tabWillClose()
    }

    // MARK: Consoles tree

    private static func treeChecks(context: WorkspaceContext) async {
        var a = context.profile
        a.id = UUID()
        a.name = "tree-local"
        var b = context.profile
        b.id = UUID()
        b.name = "tree-empty"
        _ = await QueryStores.consoles(for: a.id).create(text: "SELECT status FROM orders", database: "dataarm_shop", isOpen: false)
        _ = await QueryStores.consoles(for: a.id).create(text: "SELECT 1", database: "dataarm_shop", isOpen: false)
        QuerySettings.expandedKeys = ["root", "consoles", "conn:\(a.id.uuidString)"]
        let panel = QuerySidePanel(connectionID: a.id, history: nil, saved: QueryStores.savedQueries, scratchpads: nil)
        panel.profilesProvider = { [a, b] }
        var opened: [(UUID, UUID)] = []
        panel.onOpenScratchpad = { opened.append(($0, $1)) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        panel.frame = window.contentView!.bounds
        window.contentView!.addSubview(panel)
        panel.reload()
        await panel.waitForLoad()
        let rows = panel.visibleRows
        check("tree: shape is Scratches and Consoles ▸ Database Consoles ▸ connections ▸ consoles",
              rows.prefix(3) == ["Scratches and Consoles", "  Database Consoles", "    tree-local"]
              && rows.contains("      console.sql [tree-local]") && rows.contains("      console_1.sql [tree-local]")
              && rows.contains("    tree-empty") && rows.contains("  Favourites") && rows.contains("  History"), "\(rows)")
        if let leaf = panel.find("conn:\(b.id.uuidString)") {
            panel.activate(leaf, newTab: false)
            _ = await wait(2) { !opened.isEmpty }
            let made = await QueryStores.consoles(for: b.id).all()
            check("tree: double-click on a connection without consoles makes console.sql and opens it",
                  made.map(\.title) == ["console.sql"] && opened.first?.1 == b.id && opened.first?.0 == made.first?.id)
        } else {
            check("tree: double-click on a connection without consoles makes console.sql and opens it", false, "no row")
        }
        panel.searchText = "status"
        await panel.waitForLoad()
        let hits = panel.visibleRows
        check("tree: search filters by SQL and expands the match", hits.contains("      console.sql [tree-local]")
              && !hits.contains("      console_1.sql [tree-local]") && !hits.contains("    tree-empty"), "\(hits)")
        panel.searchText = ""
        await panel.waitForLoad()
        if let conn = panel.find("conn:\(a.id.uuidString)") { panel.outline.collapseItem(conn) }
        panel.reload()
        await panel.waitForLoad()
        check("tree: expansion is kept across reloads and saved", !panel.isExpanded("conn:\(a.id.uuidString)")
              && panel.isExpanded("consoles") && !QuerySettings.expandedKeys.contains("conn:\(a.id.uuidString)"))
        panel.renameConsole(opened.first?.0 ?? UUID(), connection: b.id, to: ConsoleNaming.withSuffix("my report")!)
        _ = await wait(2) { false }
        let renamed = await QueryStores.consoles(for: b.id).all().first?.title
        check("tree: rename keeps .sql", renamed == "my report.sql", renamed ?? "nil")
        panel.show(page: .history)
        await panel.waitForLoad()
        check("tree: History opens in the tree", panel.isExpanded("history") && panel.page == .history)
        window.close()
    }

    // MARK: Workspace: tree and right sidebar

    private static func workspaceChecks(session: Session, profile: ConnectionProfile, dir: URL) async {
        // The real main window, never shown, holding two connections at once.
        if AppServices.shared == nil {
            AppServices.shared = AppServices(options: LaunchOptions(arguments: ["DataArm", "--store-dir", dir.path]))
        }
        let scratchDB = "qtest_db_\(UInt32.random(in: 100_000...999_999))"
        let setup = QueryRunner(session: session, profile: profile, database: "dataarm_shop", history: nil)
        _ = await setup.run(StatementSplitter.split("CREATE DATABASE \(scratchDB); CREATE TABLE \(scratchDB).widgets (id INT); CREATE TABLE \(scratchDB).orders_copy (id INT)"), askedBy: .person)

        var devProfile = profile
        devProfile.id = UUID()
        devProfile.name = "dev-docker"
        var prodProfile = profile
        prodProfile.id = UUID()
        prodProfile.name = "prod-replica"
        prodProfile.environment = .production
        prodProfile.color = .red
        prodProfile.readOnly = true
        guard let dev = try? await LiveConnection.open(devProfile, secrets: InMemorySecretStore(), password: "dataarm"),
              let prod = try? await LiveConnection.open(prodProfile, secrets: InMemorySecretStore(), password: "dataarm") else {
            check("two connections open", false)
            return
        }
        let wc = WorkspaceWindowController()
        _ = wc.window
        wc.adopt(dev)
        wc.adopt(prod)
        let tree = wc.sideTree
        _ = tree.view
        let model = dev.schema
        _ = await wait(5) { model.state == .loaded && prod.schema.state == .loaded }
        check("two sessions live at once", wc.live.count == 2 && Set(tree.visibleConnectionNames).isSuperset(of: ["dev-docker", "prod-replica"]),
              "\(tree.visibleConnectionNames)")
        check("tree: only the default database is read at open", model.contents(of: "dataarm_shop")?.state == .loaded
              && model.contents(of: scratchDB) == nil && model.contents(of: "mysql") == nil)
        check("tree: databases listed under the connection", tree.visibleDatabaseNames(connection: dev.id).contains("dataarm_shop"))

        tree.expand(database: scratchDB, connection: dev.id)
        _ = await wait(5) { model.contents(of: scratchDB)?.state == .loaded }
        try? await Task.sleep(for: .milliseconds(50))
        check("tree: expanding a database reads it", tree.visibleEntryNames.contains("\(scratchDB).widgets"))
        tree.setFilter("widg")
        check("tree: filter searches loaded databases", tree.visibleEntryNames == ["\(scratchDB).widgets"], "\(tree.visibleEntryNames)")
        tree.setFilter("")
        _ = tree.selectEntry("dataarm_shop.orders")
        await model.reload()
        try? await Task.sleep(for: .milliseconds(100))
        check("tree: refresh keeps expansion and selection", tree.isExpanded(database: scratchDB, connection: dev.id)
              && tree.selectedEntryName == "dataarm_shop.orders", tree.selectedEntryName ?? "nil")

        // Tabs of both connections; the chrome follows the active one.
        wc.debugOpenQueryTab("SELECT CONNECTION_ID();", connection: dev.id)
        let devTab = wc.activeQueryTab
        wc.debugOpenQueryTab("SELECT CONNECTION_ID();", connection: prod.id)
        let prodTab = wc.activeQueryTab
        check("chrome follows the prod tab", wc.debugChrome.title == "prod-replica" && wc.debugChrome.badges.contains("Production"),
              "\(wc.debugChrome)")
        if let devTab { wc.debugSelectTab(devTab) }
        check("chrome follows the dev tab", wc.debugChrome.title == "dev-docker" && !wc.debugChrome.badges.contains("Production"),
              "\(wc.debugChrome)")
        // A console runs on its own connection whatever tab is active.
        if let prodTab, let devTab {
            wc.debugSelectTab(devTab)
            prodTab.run(.all)
            _ = await prodTab.runTask?.value
            check("a console runs on its own connection", prodTab.runner.session === prod.session && prodTab.items.count == 1
                  && devTab.runner.session === dev.session)
        }
        check("tabs keep their connection", wc.tabConnections.contains(dev.id) && wc.tabConnections.contains(prod.id))

        // History insert goes into the active console.
        if let active = wc.activeQueryTab {
            active.editor.text = "SELECT 1;\n"
            active.editor.selectedRange = NSRange(location: 10, length: 0)
            wc.sidePanel.onInsert?("SELECT 'from history';", nil)
            check("history insert targets the active console", active.editor.text == "SELECT 1;\nSELECT 'from history';", active.editor.text)
        }
        check("right sidebar is open by default", wc.isPanelOpen)
        wc.showHistory(nil)
        check("⌃⌘H shows History", wc.sidePanel.page == .history)

        // Disconnect closes only that connection's tabs.
        let ok = await wc.disconnect(prod.id)
        check("disconnect closes only its own tabs", ok && !wc.tabConnections.contains(prod.id) && wc.tabConnections.contains(dev.id)
              && wc.live[prod.id] == nil && wc.live[dev.id] != nil)

        _ = await wc.confirmClose()
        wc.markCloseApproved()
        await dev.session.close()
        _ = await setup.run(StatementSplitter.split("DROP DATABASE IF EXISTS \(scratchDB)"), askedBy: .person)
        await setup.close()
    }

    // MARK: Marks

    private static func markChecks(_ tab: QueryTab, window: NSWindow) async {
        func serverMark(_ text: String, _ needle: String) async -> (got: NSRange?, want: NSRange) {
            let done = tab.marker.serverChecksDone
            setText(tab, text)
            _ = await wait(4) { tab.marker.serverChecksDone > done }
            let want = (text as NSString).range(of: needle)
            let got = tab.editor.textView.errorMarks.first { $0.source == SyntaxMarker.Source.server }?.range
            return (got, want)
        }
        var m = await serverMark("SELEC 1", "SELEC")
        check("server mark: SELEC", m.got == m.want, "\(String(describing: m.got)) want \(m.want)")
        m = await serverMark("SELECT * FROM no_such_table_q", "no_such_table_q")
        check("server mark: unknown table", m.got == m.want, "\(String(describing: m.got)) want \(m.want)")
        m = await serverMark("SELECT nope_column FROM orders", "nope_column")
        check("server mark: unknown column", m.got == m.want, "\(String(describing: m.got)) want \(m.want)")
        let msg = tab.editor.textView.errorMarks.first { $0.source == SyntaxMarker.Source.server }?.message ?? ""
        check("server mark: hover message names the column", msg.contains("nope_column"), msg)

        // Edit inside it: the mark goes at once; an untouched statement keeps its mark.
        setText(tab, "SELECT nope_column FROM orders;\n\nSELECT * FROM no_such_table_q;")
        let done = tab.marker.serverChecksDone
        _ = await wait(4) { tab.marker.serverChecksDone > done }
        let twoMarks = tab.editor.textView.errorMarks.filter { $0.source == SyntaxMarker.Source.server }.count
        tab.editor.selectedRange = NSRange(location: 6, length: 0)
        type(tab, "x")
        let left = tab.editor.textView.errorMarks.filter { $0.source == SyntaxMarker.Source.server }
        let secondStart = (tab.editor.text as NSString).range(of: "no_such_table_q").location
        check("marks: editing a statement clears its marks at once, others stay",
              twoMarks == 2 && left.count == 1 && left.first?.range.location == secondStart,
              "before \(twoMarks), after \(left.map(\.range))")

        // Local marks show without any delay.
        setText(tab, "SELECT 'abc")
        check("local mark: unclosed string marked at once", tab.editor.textView.errorMarks.contains { $0.source == SyntaxMarker.Source.local })
        type(tab, "'")
        check("local mark: closing it clears the mark", !tab.editor.textView.errorMarks.contains { $0.source == SyntaxMarker.Source.local })

        // Warnings are amber: a name error after DDL in the same script.
        let wdone = tab.marker.serverChecksDone
        setText(tab, "CREATE TABLE q_later (a INT);\nSELECT a FROM q_later;")
        _ = await wait(4) { tab.marker.serverChecksDone > wdone }
        let warning = tab.editor.textView.errorMarks.first { $0.source == SyntaxMarker.Source.server }
        check("server mark: name error after DDL is a warning", warning?.isWarning == true, String(describing: warning))
        _ = window
    }

    // MARK: Typing numbers

    private static func typingNumbers(_ tab: QueryTab, window: NSWindow) async {
        // The bare editor in the same kind of window, for comparison: what the query tab adds is the difference.
        let bare = SQLEditorView(frame: NSRect(x: 0, y: 0, width: 1200, height: 340))
        let bareWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 340), styleMask: [.titled],
                                  backing: .buffered, defer: false)
        bareWindow.isReleasedWhenClosed = false
        bareWindow.contentView = bare
        func measure(_ script: String, label: String, editor: SQLEditorView? = nil, in win: NSWindow? = nil) async -> [Double] {
            let ed = editor ?? tab.editor
            let window = win ?? window
            ed.text = script
            let ns = ed.text as NSString
            let mid = ns.lineRange(for: NSRange(location: ns.length / 2, length: 0)).location
            ed.selectedRange = NSRange(location: mid, length: 0)
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(300))
            var totals: [Double] = []
            for ch in "SELECT o.id FROM orders o WHERE o.id = 1;\n" {
                let a = CFAbsoluteTimeGetCurrent()
                ed.textView.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
                window.displayIfNeeded()
                totals.append((CFAbsoluteTimeGetCurrent() - a) * 1000)
                try? await Task.sleep(for: .milliseconds(15))
            }
            let s = totals.sorted()
            let p50 = s[s.count / 2], p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            info(String(format: "typing, %@: keystroke to pixels p50 %.2f ms, p95 %.2f ms, max %.2f ms (local check %.2f ms)",
                        label, p50, p95, s.last!, tab.marker.lastLocalMillis))
            return s
        }
        let big = ScriptFactory.big()
        func p95(_ v: [Double]) -> Double { v[min(v.count - 1, Int(Double(v.count) * 0.95))] }
        // A busy machine slows the bare editor too, so the bar is 8 ms or the bare editor's own p95, whichever is higher.
        // Interleaved rounds, bare editor then the tab, so load on the machine hits both the same way.
        let rounds = ProcessInfo.processInfo.environment["DATAARM_TYPING_ROUNDS"].flatMap(Int.init) ?? 1
        var allHooks: [Double] = []
        var bareP95: [Double] = []
        var tabP95: [Double] = []
        for r in 0..<rounds {
            bareP95.append(p95(await measure(big, label: "1 MB script, bare editor (baseline) #\(r + 1)", editor: bare, in: bareWindow)))
            tab.resetHookTimes()
            tabP95.append(p95(await measure(big, label: "1 MB script, scratchpad tab #\(r + 1)")))
            let hooks = tab.hookMillis.sorted()
            allHooks += hooks
            if !hooks.isEmpty {
                info(String(format: "     tab hooks per key (text + caret): p50 %.3f ms, p95 %.3f ms, max %.3f ms",
                            hooks[hooks.count / 2], hooks[min(hooks.count - 1, Int(Double(hooks.count) * 0.95))], hooks.last!))
            }
        }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let base = median(bareP95)
        let s1 = median(tabP95)
        if rounds > 1 {
            info(String(format: "typing p95 over %d interleaved rounds: bare editor median %.2f ms (%@), tab median %.2f ms (%@)",
                        rounds, base, bareP95.map { String(format: "%.1f", $0) }.joined(separator: " "),
                        s1, tabP95.map { String(format: "%.1f", $0) }.joined(separator: " ")))
        }
        let bar = max(8, base + 1)
        // What the tab itself adds per key does not depend on how busy the machine is.
        let hookP95 = allHooks.sorted()[min(max(allHooks.count - 1, 0), Int(Double(allHooks.count) * 0.95))]
        check("typing: the tab adds under 0.5 ms of main-thread work per key", !allHooks.isEmpty && hookP95 < 0.5,
              String(format: "p95 %.3f ms", hookP95))
        check("typing: 1 MB script p95 under 8 ms (or the bare editor's)", s1 < bar, String(format: "p95 %.2f ms, bar %.2f", s1, bar))
        let medium = String(big.prefix(150_000))
        let s2 = p95(await measure(medium, label: "150 KB script"))
        let small = String(big.prefix(60_000))
        let s3 = p95(await measure(small, label: "60 KB script (local check on the main thread)"))
        check("typing: 60 KB script p95 under 8 ms (or the bare editor's)", s3 < bar, String(format: "p95 %.2f ms, bar %.2f", s3, bar))
        _ = s2  // Shown above; a single p95 on a busy machine is noise, so it is not judged.
        tab.editor.text = ""
    }
}
