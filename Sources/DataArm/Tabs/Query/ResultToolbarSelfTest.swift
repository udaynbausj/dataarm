import AppKit
import DataArmCore

/// Part of `--selftest-query`: the result tabs (names, pin, close, rename), the toolbar over a result (reload,
/// chart, copy format, copy, export, menus) and that it has no edit buttons.
@MainActor
enum ResultToolbarSelfTest {
    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        QuerySelfTest.check(name, ok, detail())
    }

    private static func run(_ tab: QueryTab, _ sql: String, scope: QueryScope = .all) async {
        QuerySelfTest.setText(tab, sql)
        tab.editor.selectedRange = NSRange(location: 0, length: 0)
        tab.run(scope)
        _ = await tab.runTask?.value
        await tab.pendingSort?.value
    }

    private static func firstText(_ tab: QueryTab, _ index: Int) -> String? {
        guard index < tab.items.count, case .rows(let r) = tab.items[index].outcome, let v = r.rows.first?.first,
              case .text(let s) = v else { return nil }
        return s
    }

    static func checks(_ tab: QueryTab, context: WorkspaceContext, window: NSWindow) async {
        // Settings these checks change are put back at the end.
        let savedFormat = TableCopyFormat.saved
        let savedOptions = TableCopyOptions.saved
        let savedLimit = QuerySettings.rowLimit
        let savedZebra = Theme.Grid.zebraStripes
        let savedNull = Theme.Grid.nullStyle
        TableCopyOptions.saved = TableCopyOptions()
        defer {
            TableCopyFormat.saved = savedFormat
            TableCopyOptions.saved = savedOptions
            QuerySettings.rowLimit = savedLimit
            Theme.Grid.zebraStripes = savedZebra
            Theme.Grid.nullStyle = savedNull
            tab.grid.themeSettingsChanged()
        }
        // Start clean: nothing pinned from an earlier stage.
        await run(tab, "SELECT 1")
        tab.closeUnpinned()

        // Names.
        await run(tab, "SELECT * FROM orders LIMIT 5")
        check("results: one table is named database.table", tab.strip.titles == ["Output", "dataarm_shop.orders"], "\(tab.strip.titles)")
        check("results: the toolbar shows over a result and the info line stays", !tab.toolbar.isHidden && !tab.infoBar.isHidden)
        check("results: the selected tab shows its close mark, Output never does",
              tab.strip.showsClose(.item(0)) && !tab.strip.showsClose(.output))
        await run(tab, "SELECT o.id, c.email FROM orders o JOIN customers c ON c.id = o.customer_id LIMIT 3")
        check("results: a join is Result 1", tab.strip.titles == ["Output", "Result 1"], "\(tab.strip.titles)")
        await run(tab, "SELECT 1 AS a")
        check("results: an expression is Result 1", tab.strip.titles == ["Output", "Result 1"], "\(tab.strip.titles)")
        tab.showOutput()
        check("results: Output has no toolbar", tab.toolbar.isHidden)

        // Pin: survives the next run; the unpinned results are replaced.
        await run(tab, "SELECT * FROM customers LIMIT 3;\nSELECT * FROM products LIMIT 3;")
        check("pin: two results", tab.strip.titles == ["Output", "dataarm_shop.customers", "dataarm_shop.products"], "\(tab.strip.titles)")
        tab.togglePin(0)
        check("pin: the tab shows a pin and the menu says Unpin", tab.strip.pinnedTitles == ["dataarm_shop.customers"]
              && tab.strip.button(for: .item(0))?.isPinned == true
              && tab.strip.menuItems(for: .item(0)).first?.title == "Unpin Tab")
        await run(tab, "SELECT * FROM customers LIMIT 2;\nSELECT * FROM products LIMIT 2;")
        check("pin: the next run keeps it first and adds the new results after it",
              tab.strip.titles == ["Output", "dataarm_shop.customers", "dataarm_shop.customers", "dataarm_shop.products"]
              && tab.meta.map(\.pinned) == [true, false, false], "\(tab.strip.titles) \(tab.meta.map(\.pinned))")
        if case .rows(let kept) = tab.items[0].outcome { check("pin: the pinned rows are the old run's", kept.rows.count == 3, "\(kept.rows.count)") }
        await run(tab, "SELECT 1 AS a")
        check("pin: unpinned results are replaced; a nameless one is Result 1", tab.strip.titles == ["Output", "dataarm_shop.customers", "Result 1"],
              "\(tab.strip.titles)")
        tab.togglePin(0)
        await run(tab, "SELECT 1 AS a")
        check("pin: unpinned, it goes with the next run", tab.strip.titles == ["Output", "Result 1"], "\(tab.strip.titles)")

        // Close, close others, close unpinned, rename.
        await run(tab, "SELECT * FROM customers LIMIT 3;\nSELECT * FROM products LIMIT 3;\nSELECT 5 AS e")
        tab.closeResult(0)
        check("close: a closed result is gone", tab.items.count == 2 && tab.meta.count == 2 && tab.itemOutputCountMatches
              && tab.strip.titles == ["Output", "dataarm_shop.products", "Result 1"], "\(tab.strip.titles)")
        check("close: the tab on screen stays when another one is closed", tab.selectedIndex == 1 && tab.shownResult?.index == 1,
              "\(tab.selectedIndex)")
        tab.showResult(0, status: false)
        tab.closeResult(0)
        check("close: closing the shown result shows its neighbour", tab.strip.titles == ["Output", "Result 1"]
              && tab.shownResult?.index == 0 && firstText(tab, 0) == "5", "\(tab.strip.titles)")
        tab.closeResult(0)
        check("close: the last one frees its rows and shows Output", tab.items.isEmpty && tab.gridSource == nil && tab.isShowingOutput
              && tab.strip.titles == ["Output"])
        await run(tab, "SELECT * FROM customers LIMIT 3;\nSELECT * FROM products LIMIT 3;\nSELECT 5 AS e")
        tab.togglePin(1)
        tab.closeUnpinned()
        check("close: Close All Unpinned keeps the pinned one", tab.strip.titles == ["Output", "dataarm_shop.products"], "\(tab.strip.titles)")
        await run(tab, "SELECT * FROM customers LIMIT 3;\nSELECT 5 AS e")
        tab.closeOthers(keeping: 1)
        check("close: Close Others keeps this one and the pinned ones", tab.strip.titles == ["Output", "dataarm_shop.products", "dataarm_shop.customers"],
              "\(tab.strip.titles)")
        tab.togglePin(0)
        tab.closeOthers(keeping: 1)
        tab.renameResult(0, to: "  my rows ")
        check("rename: the typed name wins", tab.strip.titles.contains("my rows"), "\(tab.strip.titles)")
        tab.renameResult(0, to: "")
        check("rename: empty goes back to the generated name", !tab.strip.titles.contains("my rows"), "\(tab.strip.titles)")
        let menu = tab.strip.menuItems(for: .item(0)).map { $0.isSeparatorItem ? "-" : $0.title }
        check("menu: tab menu items", menu == ["Pin Tab", "-", "Close", "Close Others", "Close All Unpinned", "-", "Rename…"], "\(menu)")
        QuerySelfTest.info("tab menu: \(menu)")

        // Reload: same tab, new rows, same checks as a run.
        let history = QueryStores.history(for: context.profile.id)
        await run(tab, "SELECT UUID() AS u")
        let before = firstText(tab, 0)
        let logged = await history.recent(limit: 10_000).count
        tab.togglePin(0)
        tab.reloadResult()
        check("reload: the old rows stay up while it runs", tab.replacing == 0 && firstText(tab, 0) == before)
        _ = await tab.runTask?.value
        check("reload: rows are replaced in place, tab count and pin unchanged",
              tab.items.count == 1 && firstText(tab, 0) != nil && firstText(tab, 0) != before && tab.meta[0].pinned
              && tab.replacing == nil && tab.strip.titles == ["Output", "Result 1"], "\(String(describing: before)) -> \(String(describing: firstText(tab, 0)))")
        let loggedAfter = await history.recent(limit: 10_000).count
        check("reload: goes through the normal run path (one history line)", loggedAfter - logged == 1, "\(loggedAfter - logged)")
        check("reload: the result is on screen again", tab.shownResult?.index == 0 && !tab.toolbar.stopButton.isEnabled)
        tab.togglePin(0)

        // Reload on a connection that is read-only now: the guard answers, the old rows stay.
        await run(tab, "SELECT id FROM products WHERE id = 1 FOR UPDATE")
        let proc = firstText(tab, 0)
        check("reload guard: a locking SELECT returns rows on a writable console", proc == "1", proc ?? "nil")
        context.profile.readOnly = true
        let entriesBefore = tab.output.entries.count
        tab.reloadResult()
        context.profile.readOnly = false
        check("reload guard: a read-only connection does not send a statement that could write",
              !tab.runner.isRunning && tab.replacing == nil
              && tab.output.entries.count == entriesBefore + 1 && tab.output.entries.last?.kind == .blocked
              && tab.items.count == 1 && firstText(tab, 0) == proc, "\(tab.output.entries.last?.kind as Any)")
        tab.showResult(0, status: false)

        // The reload button explains itself when it is off.
        await run(tab, "SELECT * FROM orders LIMIT 20")
        let reloadTip = tab.toolbar.reloadButton.toolTip ?? ""
        check("toolbar: reload is on with its shortcut in the tip", tab.toolbar.reloadButton.isEnabled && reloadTip.contains("⌘R"), reloadTip)
        check("toolbar: stop is off while nothing runs, and says so", !tab.toolbar.stopButton.isEnabled
              && (tab.toolbar.stopButton.toolTip ?? "").contains("nothing is running"))
        check("toolbar: DDL is on for a single table", tab.toolbar.ddlButton.isEnabled, tab.toolbar.ddlButton.toolTip ?? "")
        check("toolbar: Pin tooltip", (tab.toolbar.pinButton.toolTip ?? "").hasPrefix("Pin Tab"))

        // Format dropdown: the shared setting, ⌘C, and the extra options.
        let titles = tab.toolbar.formatMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        QuerySelfTest.info("format menu: \(titles)")
        check("format: every format and the table view's extras are offered",
              TableCopyFormat.allCases.allSatisfy { titles.contains($0.menuTitle) }
              && titles.contains("Add Column Header") && titles.contains("Add Row Header") && titles.contains("Configure CSV Formats…"), "\(titles)")
        tab.toolbar.choose(.markdown)
        check("format: choosing Markdown writes the setting the table view and the export sheet read",
              TableCopyFormat.saved == .markdown && ExportDefaults.currentFormat == .markdown
              && tab.toolbar.formatButton.title == "Markdown")
        let tick = tab.toolbar.formatMenu().items.first { $0.state == .on }?.title
        check("format: the dropdown ticks it", tick == TableCopyFormat.markdown.menuTitle, tick ?? "nil")
        tab.grid.selectRows(from: 0, to: 2)
        guard let range = tab.grid.selectedRange, let src = tab.gridSource else { check("copy: a selection", false); return }
        tab.grid.copySelection()
        await tab.waitForCopy()
        let (cols, rows) = src.slice(range)
        let want = TableCopyFormat.markdown.render(columns: cols, rows: rows, table: ResultNaming.name(of: src.result),
                                                   options: TableCopyOptions(), rowNumbers: [1, 2, 3])
        check("copy: ⌘C in Markdown equals TableCopyFormat.render byte for byte", tab.lastCopyText == want
              && NSPasteboard.general.string(forType: .string) == want, "\(tab.lastCopyText?.prefix(80) ?? "nil")")
        check("copy: it equals the plain Markdown writer too", want == ClipboardFormat.markdown.render(columns: cols, rows: rows, includeHeader: true))
        check("copy: status line", tab.lastCopyStatus == "Copied 3 rows as Markdown", tab.lastCopyStatus ?? "nil")
        TableCopyOptions.saved.addRowHeader = true
        TableCopyFormat.saved = .csv
        tab.grid.copySelection()
        await tab.waitForCopy()
        check("copy: Add Row Header puts the row numbers first", tab.lastCopyText?.hasPrefix("1,") == true, tab.lastCopyText ?? "nil")
        TableCopyOptions.saved = TableCopyOptions()
        tab.toolbar.choose(.tsv)

        // Copy to Clipboard: every loaded row, as shown.
        tab.grid(tab.grid, didClickHeaderOf: 0)
        tab.grid(tab.grid, didClickHeaderOf: 0)
        await tab.pendingSort?.value
        tab.toolbar.choose(.csv)
        tab.copyAllRows()
        await tab.waitForCopy()
        let lines = tab.lastCopyText?.split(separator: "\n") ?? []
        let topShown: String? = { if case .text(let t) = src.gridCell(row: 0, column: 0) { return t }; return nil }()
        check("copy all: 20 rows in the sort on screen", lines.count == 20 && lines.first?.hasPrefix((topShown ?? "?") + ",") == true,
              "\(lines.count) lines, first \(lines.first.map(String.init) ?? "nil")")
        check("copy all: status line", tab.lastCopyStatus == "Copied 20 rows as CSV", tab.lastCopyStatus ?? "nil")
        tab.toolbar.choose(.tsv)

        // Chart and back, with sort and filter kept.
        let sortColumn = src.spec.sortColumn
        tab.setChart(true)
        check("chart: the chart replaces the grid and the toolbar stays", !tab.chart.isHidden && tab.grid.isHidden && !tab.toolbar.isHidden
              && !tab.toolbar.metricsButton.isHidden && tab.toolbar.chartButton.isOn && !tab.toolbar.tableButton.isOn)
        check("chart: Find is off with a reason", !tab.toolbar.findButton.isEnabled && (tab.toolbar.findButton.toolTip ?? "").contains("chart"))
        tab.setChart(false)
        check("chart: back to the grid without losing the sort", tab.chart.isHidden && !tab.grid.isHidden && tab.gridSource === src
              && src.spec.sortColumn == sortColumn && sortColumn != nil && tab.grid.sortColumn == sortColumn && tab.toolbar.metricsButton.isHidden)
        tab.showResult(0, status: false)

        // Export scopes are the console's own.
        let choices = tab.exportChoices().map(\.title)
        check("export: scopes unchanged, button on", tab.toolbar.exportButton.isEnabled && choices.first == "Loaded rows (20)"
              && choices.last == "Whole result", "\(choices)")
        await run(tab, "SELECT * FROM orders")
        check("export: the whole result is the default when the limit was hit", tab.exportChoices().first?.title == "Whole result"
              && (tab.toolbar.exportButton.toolTip ?? "").contains("runs again"), "\(tab.exportChoices().map(\.title))")

        // DDL off with a reason for a join.
        await run(tab, "SELECT o.id, c.email FROM orders o JOIN customers c ON c.id = o.customer_id LIMIT 3")
        check("toolbar: DDL is off for a join and says why", !tab.toolbar.ddlButton.isEnabled
              && (tab.toolbar.ddlButton.toolTip ?? "").contains("single table"), tab.toolbar.ddlButton.toolTip ?? "")

        // Menus.
        let view = tab.viewMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        let settings = tab.settingsMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        QuerySelfTest.info("view menu: \(view)")
        QuerySelfTest.info("settings menu: \(settings)")
        check("view menu: row numbers, zebra, type icons, columns, reset",
              ["Row Numbers", "Zebra Stripes", "Type Icons in Header", "Columns", "Reset Sort and Filters"].allSatisfy(view.contains), "\(view)")
        let zebra = Theme.Grid.zebraStripes
        if let item = tab.viewMenu().items.first(where: { $0.title == "Zebra Stripes" }), let action = item.action {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
        check("view menu: Zebra Stripes toggles", Theme.Grid.zebraStripes == !zebra)
        Theme.Grid.zebraStripes = zebra
        tab.grid(tab.grid, didClickHeaderOf: 0)
        await tab.pendingSort?.value
        if let item = tab.viewMenu().items.first(where: { $0.title == "Reset Sort and Filters" }), let action = item.action {
            check("view menu: Reset is on once something is sorted", item.isEnabled)
            _ = NSApp.sendAction(action, to: item.target, from: item)
            await tab.pendingSort?.value
        }
        check("view menu: Reset puts the server's order back", tab.gridSource?.spec.sortColumn == nil && tab.gridSource?.spec.isFiltering == false)
        check("settings menu: row limit presets, custom, NULL styles, wrap",
              ["1,000 rows", "10,000 rows", "50,000 rows", "<null>", "NULL"].allSatisfy(settings.contains)
              && settings.contains(where: { $0.hasPrefix("Custom") }) && settings.contains(where: { $0.hasPrefix("Wrap Long Text") }), "\(settings)")
        if let item = tab.settingsMenu().items.first(where: { $0.title == "10,000 rows" }), let action = item.action {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
        check("settings menu: Row Limit applies to the next run", QuerySettings.rowLimit == 10_000 && QueryRunner.rowLimit == 10_000)
        if let item = tab.settingsMenu().items.first(where: { $0.title == "NULL" }), let action = item.action {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
        check("settings menu: NULL as a word", Theme.Grid.nullStyle == .italicWord)

        // No editing from a console result.
        let bad = ["add row", "delete", "revert", "submit", "preview", "commit", "rollback", "tx:", "edit"]
        let tips = tab.toolbar.toolTips.map { $0.lowercased() }
        check("toolbar: no edit buttons and no Tx control", !tips.contains { tip in bad.contains { tip.contains($0) } }
              && !tab.toolbar.controls.contains { $0 is NSPopUpButton } && tab.toolbar.controls.count == 14, "\(tips)")
        QuerySelfTest.info("toolbar tips: \(tab.toolbar.toolTips)")
    }
}
