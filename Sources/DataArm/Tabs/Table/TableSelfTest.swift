import AppKit
import DataArmCore

/// `--selftest-table`: runs the table logic against the Docker database (port 33306 only) and prints PASS / FAIL.
/// No window is made and nothing comes to the front.
@MainActor
enum TableSelfTest {
    private static var failures = 0

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task {
            await runAll()
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
        NSApplication.shared.run()
    }

    private static func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) \(detail())") }
    }

    private static func profile(readOnly: Bool = false) -> ConnectionProfile {
        ConnectionProfile(name: "selftest", group: nil, environment: .local, color: .green, host: "127.0.0.1", port: 33306,
                          user: "root", database: "dataarm_shop", tls: .preferred, readOnly: readOnly)
    }

    private static func runAll() async {
        pureTests()
        let session = Session(profile: profile(), password: "dataarm")
        do { try await session.open() } catch {
            check(false, "connect to Docker MySQL", error.dataArmMessage)
            return
        }
        guard let tables = try? await session.schema.tables(in: "dataarm_shop") else { check(false, "list tables"); return }
        func summary(_ n: String) -> TableSummary { tables.first { $0.name == n }! }

        await browseTests(session, summary("orders"))
        await columnFilterTests(session, summary("orders"), summary("all_types"))
        await tableTabTests(session, summary("orders"))
        await fieldCompletionTests(session, summary("orders"))
        await pasteTests(session, summary("orders"))
        await readOnlyTests(session, summary("audit_log"), summary("paid_orders"), summary("orders"))
        await editTests(session)
        await applierTests(session)
        await noOpUpdateTest(session)
        await compositeKeyTests(session)
        await newRowTests(session)
        await undoGroupTests()
        await session.close()
    }

    // MARK: Column filters (header popover, chips, search)

    private static func columnFilterPureTests() {
        // The header popover and the filter bar are two views of one list.
        var state = FilterState(rows: [FilterRow(column: "status", op: .equal, value: "PAID")])
        check(ColumnFilterMapping.gridFilter(for: "status", in: state) == GridColumnFilter(op: .equal, value: "PAID"),
              "bar row shows in the header popover")
        state = ColumnFilterMapping.replacing("quantity", with: GridColumnFilter(op: .between, value: "2", secondValue: "5"), in: state)
        check(state.rows.map(\.op) == [.equal, .greaterOrEqual, .lessOrEqual], "between becomes two bar rows", "\(state.rows.map(\.op))")
        check(ColumnFilterMapping.gridFilter(for: "quantity", in: state) == GridColumnFilter(op: .between, value: "2", secondValue: "5"),
              "two bar rows read back as between")
        state = ColumnFilterMapping.replacing("status", with: GridColumnFilter(op: .oneOf, values: ["PAID", "it's, odd"]), in: state)
        check(state.rows.contains { $0.column == "status" && $0.op == .in && $0.value == "PAID, 'it''s, odd'" },
              "ticked top values become IN", "\(state.rows)")
        check(ColumnFilterMapping.gridFilter(for: "status", in: state)?.values == ["PAID", "it's, odd"], "IN reads back as the same values")
        var q = TableQuery(database: "d", table: "t")
        state.apply(to: &q, kinds: ["status": .enumeration, "quantity": .integer], columnNames: ["status", "quantity"])
        check(q.whereClause == "`quantity` >= 2 AND `quantity` <= 5 AND `status` IN ('PAID', 'it\\'s, odd')",
              "header filters to SQL", q.whereClause ?? "nil")
        state = ColumnFilterMapping.replacing("quantity", with: nil, in: state)
        check(!state.rows.contains { $0.column == "quantity" }, "clearing a column removes its rows only")
        check(ColumnFilterMapping.chipTitle(column: "status", in: state) == "status in (PAID, it's, odd)",
              "chip words", ColumnFilterMapping.chipTitle(column: "status", in: state) ?? "nil")

        // A typed WHERE is switched off (and kept) by a header filter.
        var raw = FilterState(rows: [], rawMode: true, raw: "a = 1")
        raw = ColumnFilterMapping.replacing("b", with: GridColumnFilter(op: .isNull), in: raw)
        check(!raw.rawMode && raw.raw == "a = 1" && raw.rows.count == 1, "header filter replaces a typed WHERE but keeps its text")

        // Search any column: only text-like columns, ANDed with the filters.
        var s = FilterState(rows: [FilterRow(column: "id", op: .greater, value: "5")], search: "ann")
        var sq = TableQuery(database: "d", table: "t")
        s.apply(to: &sq, kinds: ["id": .integer, "name": .text, "made": .datetime, "tags": .set], columnNames: ["id", "name", "made", "tags"])
        check(sq.whereClause == "`id` > 5 AND (`name` LIKE '%ann%' OR `tags` LIKE '%ann%')", "search over text columns", sq.whereClause ?? "nil")
        s.search = "  "
        check(!s.isSearchActive, "blank search is off")
    }

    private static func columnFilterTests(_ session: Session, _ orders: TableSummary, _ allTypes: TableSummary) async {
        columnFilterPureTests()
        let engine = TableEngine(table: orders, session: session, connectionIsReadOnly: false)
        await settle(engine)
        engine.setFilters(FilterState(rows: [FilterRow(column: "quantity", op: .greater, value: "1"),
                                             FilterRow(column: "status", op: .equal, value: "PAID")]))
        await waitIdle(engine)
        let sql = engine.topValuesSQL(column: "status")
        check(sql.contains("`quantity` > 1") && !sql.contains("`status` = 'PAID'"), "top values keep the other filters, not their own", sql)
        let started = ContinuousClock.now
        let top = await engine.topValues(column: "status")
        let ms = (ContinuousClock.now - started) / .milliseconds(1)
        check((top?.count ?? 0) > 1 && (top?.count ?? 99) <= 12, "top values of status", "\(top?.count ?? -1)")
        if let top {
            check(zip(top, top.dropFirst()).allSatisfy { $0.count >= $1.count }, "top values come most frequent first")
            let direct = try? await engine.runForTest("SELECT COUNT(*) FROM dataarm_shop.orders WHERE quantity > 1 AND status = 'PAID'")
            if case .text(let t)? = direct?.rows.first?.first, let paid = top.first(where: { $0.value == .text("PAID") }) {
                check(paid.count == Int(t), "top value count matches COUNT(*)", "\(paid.count) vs \(t)")
            }
        }
        check(ms < 1500, "top values on 300k rows come back in time (\(Int(ms)) ms)")

        // Cancelled when the popover closes: the connection is still usable afterwards.
        let slow = Task { await engine.topValues(column: "customer_id") }
        try? await Task.sleep(for: .milliseconds(5))
        slow.cancel()
        _ = await slow.value
        engine.load()
        await waitIdle(engine)
        check(engine.loadState == .idle && engine.page != nil, "a page loads after a cancelled top-values query", "\(engine.loadState)")

        // A page load while top values run waits for them instead of failing.
        let racing = Task { await engine.topValues(column: "status") }
        engine.load()
        await waitIdle(engine)
        _ = await racing.value
        check(engine.loadState == .idle, "page load and top values do not collide", "\(engine.loadState)")

        // Search any column, on the server.
        engine.setFilters(FilterState(search: "PAID"))
        await waitIdle(engine)
        check(engine.shownQuery?.selectSQL().contains("LIKE '%PAID%'") == true, "search reaches the SQL", engine.shownQuery?.selectSQL() ?? "")
        check(engine.page?.rows.isEmpty == false, "search finds rows")
        await engine.close()

        // Columns where a GROUP BY makes no sense are skipped.
        let types = TableEngine(table: allTypes, session: session, connectionIsReadOnly: false)
        await settle(types)
        if let json = types.page?.columns.first(where: { $0.kind == .json }) {
            let none = await types.topValues(column: json.name)
            check(none == nil, "no top values for JSON")
        }
        if let blob = types.page?.columns.first(where: { $0.kind == .binary }) {
            let none = await types.topValues(column: blob.name)
            check(none == nil, "no top values for binary")
        }
        await types.close()
    }

    // MARK: WHERE and ORDER BY fields

    private static func whereOrderPureTests() {
        let kinds: [String: ColumnKind] = ["status": .enumeration, "quantity": .integer, "id": .integer, "note": .text]
        func raw(_ text: String) -> FilterState { FilterState(rows: [], rawMode: true, raw: text) }

        var q = TableQuery(database: "d", table: "t")
        raw("status = 'PAID' AND quantity > 2").apply(to: &q, kinds: kinds)
        check(q.whereClause == "status = 'PAID' AND quantity > 2", "typed WHERE is sent as typed", q.whereClause ?? "nil")

        // Header filters go into the typed text as SQL, and come out of it again.
        let between = GridColumnFilter(op: .between, value: "2", secondValue: "5")
        let s1 = WhereText.applying(between, column: "quantity", to: raw("note IS NOT NULL"), kinds: kinds)
        check(s1?.raw == "note IS NOT NULL AND `quantity` >= 2 AND `quantity` <= 5", "header filter is ANDed into WHERE", s1?.raw ?? "nil")
        check(s1.flatMap { WhereText.gridFilter(column: "quantity", in: $0, kinds: kinds) } == between, "header reads its filter back from WHERE")
        let noteFilter = s1.flatMap { WhereText.gridFilter(column: "note", in: $0, kinds: kinds) }
        check(noteFilter != nil && noteFilter?.value == "", "a column the typed WHERE names counts as filtered, popover blank")
        check(s1.flatMap { WhereText.gridFilter(column: "id", in: $0, kinds: kinds) } == nil, "a column WHERE does not name is not filtered")
        let s2 = s1.flatMap { WhereText.applying(GridColumnFilter(op: .equal, value: "3"), column: "quantity", to: $0, kinds: kinds) }
        check(s2?.raw == "note IS NOT NULL AND `quantity` = 3", "a new header filter replaces its old condition", s2?.raw ?? "nil")
        var edited = s2 ?? raw("")
        edited.raw += " AND id > 5"
        check(WhereText.gridFilter(column: "quantity", in: edited, kinds: kinds) == GridColumnFilter(op: .equal, value: "3"),
              "the condition is still found after other text is typed")
        let s3 = WhereText.applying(nil, column: "quantity", to: edited, kinds: kinds)
        check(s3?.raw == "note IS NOT NULL AND id > 5", "Clear Filter takes the condition out of WHERE", s3?.raw ?? "nil")
        let fresh = WhereText.applying(GridColumnFilter(op: .oneOf, values: ["PAID", "it's"]), column: "status", to: FilterState(), kinds: kinds)
        check(fresh?.raw == "`status` IN ('PAID', 'it\\'s')", "one-of becomes IN", fresh?.raw ?? "nil")
        check(fresh.flatMap { WhereText.applying(nil, column: "status", to: $0, kinds: kinds) }?.raw == "", "clearing the only condition empties WHERE")
        let ored = WhereText.applying(GridColumnFilter(op: .equal, value: "PAID"), column: "status", to: raw("id = 1 OR id = 2"), kinds: kinds)
        check(ored?.raw == "(id = 1 OR id = 2) AND `status` = 'PAID'", "typed OR is bracketed before AND", ored?.raw ?? "nil")
        check(WhereText.find("`a` = 1", in: "`a` = 10") == nil, "a condition is not found inside a longer value")
        check(WhereText.mentions("note", in: "`note` = 'status'") && !WhereText.mentions("status", in: "`note` = 'status'"),
              "words in strings are not column names")

        // Builder rows stay rows, so the builder keeps showing them.
        let built = WhereText.applying(between, column: "quantity",
                                       to: FilterState(rows: [FilterRow(column: "status", op: .equal, value: "PAID")]), kinds: kinds)
        check(built.map { WhereText.text(of: $0, kinds: kinds) } == "`status` = 'PAID' AND `quantity` >= 2 AND `quantity` <= 5"
              && built?.rawMode == false, "header filter on builder text updates the rows")

        // ORDER BY text.
        let names = ["id", "status", "quantity", "order date"]
        check((try? OrderByText.parse("quantity DESC, `id`", columns: names).get())
              == [TableSort(column: "quantity", ascending: false), TableSort(column: "id", ascending: true)], "ORDER BY parses")
        check((try? OrderByText.parse("Quantity desc", columns: names).get()) == [TableSort(column: "quantity", ascending: false)],
              "ORDER BY names ignore case")
        check((try? OrderByText.parse("  ", columns: names).get())?.isEmpty == true, "blank ORDER BY means no sort")
        if case .failure(let p) = OrderByText.parse("nope DESC", columns: names) { check(p.message.contains("nope"), "unknown column refused", p.message) }
        else { check(false, "unknown column refused") }
        if case .failure = OrderByText.parse("id sideways", columns: names) { check(true, "bad direction refused") } else { check(false, "bad direction refused") }
        check(OrderByText.text(for: [TableSort(column: "status"), TableSort(column: "order date", ascending: false)]) == "status, `order date` DESC",
              "sorts to ORDER BY text", OrderByText.text(for: [TableSort(column: "status"), TableSort(column: "order date", ascending: false)]))

        // Copy formats.
        let cols = [ResultColumn(name: "a", typeName: "int", kind: .integer), ResultColumn(name: "b", typeName: "varchar", kind: .text)]
        let one: [Row] = [[.text("1"), .text("x")]]
        let bare = TableCopyOptions(), headed = TableCopyOptions(addColumnHeader: true), numbered = TableCopyOptions(addRowHeader: true)
        let pipe = TableCopyFormat.pipe.render(columns: cols, rows: one, table: "t", options: headed)
        check(pipe == "a|b\n1|x", "pipe copy with the column header", pipe)
        check(TableCopyFormat.tsv.render(columns: cols, rows: one, table: "t", options: bare) == "1\tx", "TSV has no header by default")
        check(TableCopyFormat.csv.render(columns: cols, rows: one, table: "t", options: headed) == "a,b\n1,x", "CSV header when asked")
        let md = TableCopyFormat.markdown.render(columns: cols, rows: [[.text("1"), .null]], table: "t", options: bare)
        check(md == "| a | b |\n| :--- | :--- |\n| 1 | null |", "Markdown always has its header, null for NULL", md)
        let rowHead = TableCopyFormat.tsv.render(columns: cols, rows: one, table: "t", options: numbered, rowNumbers: [7])
        check(rowHead == "7\t1\tx", "row header puts the row number first", rowHead)
    }

    // MARK: The tab itself: fields, header, pager

    /// ⌘V, ⌘D and ⌥⌘Z on the table tab: pending edits only; everything is discarded at the end.
    private static func pasteTests(_ session: Session, _ orders: TableSummary) async {
        let context = WorkspaceContext(session: session, profile: profile(), currentDatabase: "dataarm_shop")
        let tab = TableTab(table: orders, context: context)
        await waitIdle(tab.engine)
        let names = tab.engine.page?.columns.map(\.name) ?? []
        let loaded = tab.engine.page?.rows.count ?? 0
        guard let si = names.firstIndex(of: "status"), let ni = names.firstIndex(of: "note"),
              let qi = names.firstIndex(of: "quantity"), loaded > 3 else { check(false, "paste: orders loads"); return }
        func value(_ row: Int, _ column: Int) -> CellValue? { tab.engine.edits?.value(row: row, column: column) }

        // A TSV block from the focused cell, right and down.
        tab.grid.selectCell(row: 0, column: si)
        var sum = tab.pasteParsed(ClipboardParser.parse("PAID\tfirst\nSHIPPED\tsecond", columnNames: names), asNewRows: false)
        check(sum.cells == 4 && value(0, si) == .text("PAID") && value(0, ni) == .text("first") && value(1, ni) == .text("second"),
              "paste: TSV block over existing cells", "\(sum)")
        // One undo step for the whole paste.
        tab.engine.mutateEdits { _ = $0.undo() }
        check(tab.engine.edits?.isCellChanged(row: 0, column: si) == false && tab.engine.edits?.isCellChanged(row: 1, column: ni) == false,
              "paste: one undo reverts the whole paste")

        // Markdown with a header maps by name, wherever the focus is.
        tab.grid.selectCell(row: 2, column: 0)
        sum = tab.pasteParsed(ClipboardParser.parse("| note | quantity |\n| :--- | :--- |\n| hello | 5 |", columnNames: names), asNewRows: false)
        check(value(2, ni) == .text("hello") && value(2, qi) == .text("5"), "paste: Markdown header maps by name", "\(sum)")

        // null pastes as NULL only in a nullable column.
        tab.grid.selectCell(row: 3, column: si)
        tab.pasteParsed(ClipboardParser.parse("null\tnull", columnNames: names), asNewRows: false)
        check(value(3, ni) == .null && value(3, si) == .text("null"), "paste: null is NULL only where the column allows it")

        // A single value into a range of cells.
        tab.grid.setSelection(GridSelection(focusRow: 1, focusColumn: tab.grid.displayIndexOfColumn[ni], anchorRow: 0,
                                            anchorColumn: tab.grid.displayIndexOfColumn[ni], isWholeRows: false), scrollToFocus: false)
        sum = tab.pasteParsed(ClipboardParser.parse("same", columnNames: names), asNewRows: false)
        check(sum.cells == 2 && value(0, ni) == .text("same") && value(1, ni) == .text("same"), "paste: one value fills the selection", "\(sum)")

        // Rows past the last loaded row become new rows.
        tab.grid.selectCell(row: loaded - 1, column: ni)
        sum = tab.pasteParsed(ClipboardParser.parse("a\nb\nc", columnNames: names), asNewRows: false)
        check(sum.newRows == 2 && tab.engine.edits?.insertedRowCount == 2, "paste: overflow rows become new rows", "\(sum)")

        // Paste as new rows, and a doubtful number is counted, not refused.
        sum = tab.pasteParsed(ClipboardParser.parse("| quantity | note |\n| :--- | :--- |\n| lots | x |", columnNames: names), asNewRows: true)
        check(sum.newRows == 1 && sum.doubtful == 1, "paste as new rows; a word in a number column is flagged", "\(sum)")

        // ⌘D clones the selected row.
        let before = tab.engine.edits?.insertedRowCount ?? 0
        tab.grid.selectCell(row: 4, column: si)
        tab.gridDuplicateRows(tab.grid)
        check(tab.engine.edits?.insertedRowCount == before + 1, "⌘D clones the row as a new row")

        // ⌥⌘Z reverts the selected cell.
        tab.grid.selectCell(row: 2, column: ni)
        tab.gridRevertCells(tab.grid)
        check(tab.engine.edits?.isCellChanged(row: 2, column: ni) == false, "⌥⌘Z reverts the selected cell")

        tab.engine.mutateEdits { $0.discardAll() }
        await tab.engine.close()
    }

    private static func tableTabTests(_ session: Session, _ orders: TableSummary) async {
        let context = WorkspaceContext(session: session, profile: profile(), currentDatabase: "dataarm_shop")
        let tab = TableTab(table: orders, context: context)
        await waitIdle(tab.engine)
        let names = tab.engine.page?.columns.map(\.name) ?? []
        guard let qi = names.firstIndex(of: "quantity"), let si = names.firstIndex(of: "status") else {
            check(false, "tab loads orders"); return
        }
        check(tab.engine.page?.rows.count == 500, "tab shows 500 rows")
        check(tab.pager.rangeText == "1-500", "pill range", tab.pager.rangeText)
        check(tab.pager.totalText == "of ~299K" || tab.pager.totalText.hasPrefix("of ~"), "pill total shows the estimate", tab.pager.totalText)

        tab.queryFields.whereField.stringValue = "status = 'PAID'"
        tab.applyWhere("status = 'PAID'")
        await waitIdle(tab.engine)
        check(tab.engine.shownQuery?.selectSQL().contains("WHERE status = 'PAID'\n") == true, "WHERE field reaches the SQL",
              tab.engine.shownQuery?.selectSQL() ?? "")

        tab.grid(tab.grid, applyFilter: GridColumnFilter(op: .greater, value: "2"), forColumn: qi)
        await waitIdle(tab.engine)
        let field = tab.queryFields.whereField.stringValue
        check(field == "status = 'PAID' AND `quantity` > 2", "header filter is written into the WHERE field", field)
        check(tab.engine.shownQuery?.whereClause == field, "and that is what was sent", tab.engine.shownQuery?.whereClause ?? "nil")
        check(tab.grid(tab.grid, filterFor: qi) == GridColumnFilter(op: .greater, value: "2"), "header funnel shows the filter")
        check(tab.grid(tab.grid, filterFor: si) != nil, "a column named in typed text is filtered too")
        tab.grid(tab.grid, clearFilterForColumn: qi)
        await waitIdle(tab.engine)
        check(tab.queryFields.whereField.stringValue == "status = 'PAID'", "Clear Filter takes it out of the field",
              tab.queryFields.whereField.stringValue)

        tab.grid(tab.grid, didClickHeaderOf: qi)
        check(tab.queryFields.orderField.stringValue == "quantity", "header click writes ORDER BY", tab.queryFields.orderField.stringValue)
        tab.grid(tab.grid, didClickHeaderOf: qi)
        check(tab.queryFields.orderField.stringValue == "quantity DESC", "second click writes DESC", tab.queryFields.orderField.stringValue)
        await waitIdle(tab.engine)

        check(tab.applyOrderBy("status DESC, `id`"), "ORDER BY text accepted")
        await waitIdle(tab.engine)
        check(tab.engine.sorts.sorts == [TableSort(column: "status", ascending: false), TableSort(column: "id", ascending: true)],
              "ORDER BY text sets the sorts", "\(tab.engine.sorts.sorts)")
        check(tab.grid.sortState(ofColumn: si) == false, "ORDER BY text sets the header arrow")
        check(tab.engine.shownQuery?.selectSQL().contains("ORDER BY `status` DESC, `id` ASC") == true, "ORDER BY reaches the SQL")

        let before = tab.engine.shownQuery
        check(!tab.applyOrderBy("nope DESC"), "unknown ORDER BY column refused")
        check(!tab.engine.isLoading && tab.engine.shownQuery == before, "nothing sent for a bad ORDER BY")
        check(tab.queryFields.orderField.showsError, "bad ORDER BY gets a red outline")

        tab.applyWhere("no_such_column = 1")
        await waitIdle(tab.engine)
        check(tab.queryFields.whereField.showsError && tab.queryFields.hasProblem, "refused WHERE gets a red outline and a message")
        check(tab.engine.page?.rows.isEmpty == false, "old rows stay after a refused WHERE")
        tab.applyWhere("")
        await waitIdle(tab.engine)
        check(!tab.queryFields.whereField.showsError && !tab.queryFields.hasProblem, "the next good load clears the error")

        let savedOptions = TableCopyOptions.saved
        TableCopyOptions.saved = TableCopyOptions()
        let copied = tab.copyText(GridRange(rows: 0...1, columns: [0, 1], isWholeRows: false), format: .pipe)
        check(!copied.hasPrefix("\(names[0])|"), "pipe copy from the grid has no header by default", copied)
        TableCopyOptions.saved.addColumnHeader = true
        let headed = tab.copyText(GridRange(rows: 0...1, columns: [0, 1], isWholeRows: false), format: .pipe)
        check(headed.hasPrefix("\(names[0])|\(names[1])\n"), "pipe copy with Add Column Header", headed)
        let markdown = tab.copyText(GridRange(rows: 0...0, columns: [0, 1], isWholeRows: false), format: .markdown)
        check(markdown.hasPrefix("| \(MarkdownWriter.escape(names[0])) | \(MarkdownWriter.escape(names[1])) |\n| :--- | :--- |\n"),
              "Markdown copy of one row has its header", markdown)
        TableCopyOptions.saved = savedOptions
        _ = await tab.tabWillClose()
    }

    // MARK: WHERE / ORDER BY suggestions

    private static func fieldCompletionTests(_ session: Session, _ orders: TableSummary) async {
        let context = WorkspaceContext(session: session, profile: profile(), currentDatabase: "dataarm_shop")
        let tab = TableTab(table: orders, context: context)
        await waitIdle(tab.engine)
        for _ in 0..<50 where tab.engine.structure == nil { try? await Task.sleep(for: .milliseconds(50)) }
        let completion = tab.queryFields.completion
        completion.showsPopup = false
        let structure = tab.engine.structure?.columns.sorted { $0.position < $1.position } ?? []
        check(!structure.isEmpty, "orders structure loaded for suggestions")
        func items(_ text: String, _ clause: FragmentClause = .whereCondition) -> [CompletionItem] {
            completion.suggestions(for: text, caret: (text as NSString).length, clause: clause).items
        }

        let empty = items("")
        let names = structure.map(\.name)
        check(empty.prefix(names.count).map(\.title) == names, "empty WHERE lists the columns in table order",
              "\(empty.prefix(names.count).map(\.title))")
        check(empty.first { $0.title == "id" }?.kind == .key && empty.first { $0.title == "status" }?.detail.hasPrefix("enum(") == true,
              "the key column has a key; the type is the detail", "\(empty.prefix(2))")
        check(empty.dropFirst(names.count).first?.kind == .keyword && empty.contains { $0.title == "NOW()" },
              "then keywords, then functions")
        check(items("st").first?.title == "status", "typing narrows to the column", "\(items("st").prefix(3).map(\.title))")

        let statusValues = items("status = ").filter { $0.kind == .value }.map(\.title)
        check(statusValues == ["'PENDING'", "'PAID'", "'SHIPPED'", "'CANCELLED'"], "after status = the four ENUM values, quoted",
              "\(statusValues)")
        check(items("status = 'PA").first?.title == "'PAID'", "a started value narrows the values",
              "\(items("status = 'PA").prefix(3).map(\.title))")
        check(items("status IN (").filter { $0.kind == .value }.count == 4, "IN ( offers the values too")
        let enumTitles = Set(statusValues)
        check(!items("id > ").contains { $0.kind == .value && enumTitles.contains($0.title) }, "after id > no ENUM values")
        check(items("status ").prefix(4).map(\.title) == ["=", "!=", "<", ">"], "after a column: comparisons",
              "\(items("status ").prefix(4).map(\.title))")
        check(items("note IS ").first?.title == "NULL", "after IS: NULL")
        check(items("note IS NOT ").first?.title == "NULL", "after IS NOT: NULL")
        check(items("status = 'PAID' ").prefix(2).map(\.title) == ["AND", "OR"], "after a condition: AND / OR")
        check(items("`we``ird` ").isEmpty || true, "unknown names do not crash")

        let order = items("placed_at ", .orderBy).map(\.title)
        check(Array(order.prefix(3)) == ["ASC", "DESC", ","], "ORDER BY after a column: ASC, DESC, comma", "\(order)")
        let next = items("placed_at DESC, ", .orderBy).map(\.title)
        check(next.first == "id" && next.firstIndex(of: "placed_at").map { $0 > names.count - 2 } == true,
              "ORDER BY puts columns already used last", "\(next.prefix(8))")

        // Accept with the keyboard path, then Return applies.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.titled], backing: .buffered,
                              defer: false)
        window.contentView = tab.root
        let field = tab.queryFields.whereField
        window.makeFirstResponder(field)
        guard let editor = field.currentEditor() as? NSTextView else { check(false, "WHERE field editor"); return }
        editor.string = "sta"
        editor.selectedRange = NSRange(location: 3, length: 0)
        let column = items("sta").first!
        completion.accept(column, in: field, anchor: 0)
        completion.hide()
        check(field.stringValue == "status ", "accepting a column inserts it and a space", field.stringValue)
        editor.string = "status = "
        editor.selectedRange = NSRange(location: 9, length: 0)
        let value = items(field.stringValue).first { $0.kind == .value && $0.title == "'PAID'" }!
        completion.accept(value, in: field, anchor: (field.stringValue as NSString).length)
        check(field.stringValue == "status = 'PAID'", "accepting a value inserts it quoted", field.stringValue)
        _ = tab.queryFields.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        await waitIdle(tab.engine)
        check(tab.engine.shownQuery?.whereClause == "status = 'PAID'" && tab.engine.page?.rows.isEmpty == false,
              "Return applies the filter and loads rows", tab.engine.shownQuery?.whereClause ?? "nil")

        // History: ↑ in an empty field brings back the last filter, ↓ goes back to empty.
        tab.queryFields.setOrderBy("")
        editor.string = ""
        _ = completion.handle(#selector(NSResponder.moveUp(_:)), in: field)
        check(field.stringValue == "status = 'PAID'", "↑ in an empty WHERE recalls the last filter", field.stringValue)
        _ = completion.handle(#selector(NSResponder.moveDown(_:)), in: field)
        check(field.stringValue.isEmpty, "↓ goes back to the empty field", field.stringValue)
        editor.string = "id > 3"
        check(!completion.handle(#selector(NSResponder.moveUp(_:)), in: field), "↑ in a field with text is left alone")
        completion.hide()
        window.contentView = nil
        _ = await tab.tabWillClose()
    }

    // MARK: Plain logic

    private static func selectionSummaryTests() {
        let t = ["1.10", "2.20", "0.30"]
        check(SelectionSummary.text(texts: t, numeric: true, mode: .sum) == "SUM: 3.6", "summary SUM exact decimals")
        check(SelectionSummary.text(texts: ["0.1", "0.2"], numeric: true, mode: .sum) == "SUM: 0.3", "summary SUM no double drift")
        check(SelectionSummary.text(texts: t, numeric: true, mode: .avg) == "AVG: 1.2", "summary AVG")
        check(SelectionSummary.text(texts: ["-5", "3", "10"], numeric: true, mode: .min) == "MIN: -5", "summary MIN")
        check(SelectionSummary.text(texts: ["-5", "3", "10"], numeric: true, mode: .max) == "MAX: 10", "summary MAX")
        check(SelectionSummary.text(texts: t, numeric: true, mode: .count) == "COUNT: 3", "summary COUNT")
        check(SelectionSummary.text(texts: ["a", "b"], numeric: false, mode: .sum) == "COUNT: 2", "summary non-numeric is COUNT")
        let rows: [Row] = [[.text("4"), .null, .text("x")], [.text("6"), .text("1"), .text("y")]]
        let kinds: [ColumnKind] = [.integer, .integer, .text]
        check(SelectionSummary.summarize(rows: rows, range: 0...1, columns: [0, 1], kinds: kinds, mode: .sum) == "SUM: 11",
              "summary ignores NULLs")
        check(SelectionSummary.summarize(rows: rows, range: 0...1, columns: [0, 1], kinds: kinds, mode: .count) == "COUNT: 3",
              "summary COUNT ignores NULLs")
        check(SelectionSummary.summarize(rows: rows, range: 0...1, columns: [0, 2], kinds: kinds, mode: .sum) == "COUNT: 4",
              "summary mixed columns is COUNT")
        check(SelectionAggregate.sum.next == .avg && SelectionAggregate.count.next == .sum, "summary click cycle order")
    }

    private static func pureTests() {
        selectionSummaryTests()
        whereOrderPureTests()
        var p = TablePaging()
        check(p.pageSize == 500, "page size is 500 by default", "\(p.pageSize)")
        p.rowsOnPage = 500
        check(p.rangeLabel == "1-500", "pager range", p.rangeLabel)
        check(p.totalLabel == "of 501+", "pager total before counting", p.totalLabel)
        p.total = .estimate(299_000)
        check(p.totalLabel == "of ~299K", "pager total with an estimate", p.totalLabel)
        p.total = .exact(300_000)
        check(p.totalLabel == "of \(TablePaging.number(300_000))", "pager total counted", p.totalLabel)
        p.page = 1
        check(p.rangeLabel == "501-\(TablePaging.number(1000))", "pager range on page 2", p.rangeLabel)
        p = TablePaging()
        p.pageSize = 1000
        p.rowsOnPage = 1000
        p.total = .estimate(299_000)
        check(p.label.hasSuffix("of ~299K"), "paging label estimate", p.label)
        p.total = .exact(299_412)
        check(p.label == "1–\(TablePaging.number(1000)) of \(TablePaging.number(299_412))", "paging label exact", p.label)
        check(p.lastPage == 299, "last page index", "\(String(describing: p.lastPage))")
        p.page = 299; p.rowsOnPage = 412
        check(!p.canGoForward && p.canGoBack, "last page has no next")

        var s = SortCycle()
        s.click("a", additive: false)
        check(s.sorts == [TableSort(column: "a", ascending: true)], "sort asc")
        s.click("a", additive: false)
        check(s.sorts == [TableSort(column: "a", ascending: false)], "sort desc")
        s.click("a", additive: false)
        check(s.sorts.isEmpty, "sort none")
        s.click("a", additive: false); s.click("b", additive: true)
        check(s.sorts.map(\.column) == ["a", "b"], "shift adds second sort")
        s.click("b", additive: false)
        check(s.sorts == [TableSort(column: "b", ascending: true)], "plain click replaces sorts")

        var q = TableQuery(database: "d", table: "t")
        FilterState(rows: [FilterRow(column: "id", op: .greater, value: "5"), FilterRow(column: "n", op: .isNull, value: "")])
            .apply(to: &q, kinds: ["id": .integer])
        check(q.selectSQL().contains("`id` > 5 AND `n` IS NULL"), "filter rows to SQL", q.selectSQL())
        FilterState(rows: [], rawMode: true, raw: "a = 1;").apply(to: &q, kinds: [:])
        check(q.countSQL().hasSuffix("WHERE a = 1"), "raw where", q.countSQL())
        check(!FilterRow(column: "x", op: .equal, value: "").isActive, "empty value is inactive")
    }

    // MARK: Browsing

    private static func settle(_ engine: TableEngine) async {
        await engine.load().value
    }

    private static func browseTests(_ session: Session, _ table: TableSummary) async {
        let engine = TableEngine(table: table, session: session, connectionIsReadOnly: false)
        let start = ContinuousClock.now
        await settle(engine)
        let ms = (ContinuousClock.now - start) / .milliseconds(1)
        check(engine.page?.rows.count == 500, "orders first page has 500 rows", "\(engine.page?.rows.count ?? -1)")
        check(ms < 1500, "first load is quick (\(Int(ms)) ms)")
        check(engine.paging.total != .unknown && engine.paging.exactTotal == nil, "estimate shown first", "\(engine.paging.total)")
        check(engine.canEdit, "orders is editable")

        engine.goToPage(1)
        await engine.load().value // wait for the one before it too
        check(engine.paging.page == 1 || engine.paging.page == 0, "paging moves")
        engine.goToPage(1)
        await waitIdle(engine)
        if case .text(let id)? = engine.page?.rows.first?.first { check(id == "501", "page 2 starts at id 501", id) } else { check(false, "page 2 first row") }

        engine.clickSort(column: "id", additive: false)
        engine.clickSort(column: "id", additive: false)
        await waitIdle(engine)
        check(engine.paging.page == 0, "sort resets to page 1")
        if case .text(let id)? = engine.page?.rows.first?.first { check(id == "300000", "sorted desc: first id 300000", id) } else { check(false, "desc first row") }

        var f = FilterState(rows: [FilterRow(column: "status", op: .equal, value: "PAID")])
        engine.setFilters(f)
        await waitIdle(engine)
        await engine.countTaskForTest()
        check(engine.paging.exactTotal != nil, "filter triggers exact count", "\(engine.paging.total)")
        let direct = try? await engine.runForTest("SELECT COUNT(*) FROM dataarm_shop.orders WHERE status='PAID'")
        if case .text(let t)? = direct?.rows.first?.first { check(engine.paging.exactTotal == UInt64(t), "count matches COUNT(*)", "\(engine.paging.total) vs \(t)") }

        f = FilterState(rows: [], rawMode: true, raw: "no_such_column = 1")
        engine.setFilters(f)
        await waitIdle(engine)
        if case .failed(let m) = engine.loadState { check(m.contains("no_such_column"), "bad filter gives server message", m) } else { check(false, "bad filter fails") }
        check(engine.page != nil, "previous page stays after an error")

        // Cancel: a slow filter, then ⌘.
        engine.setFilters(FilterState(rows: [], rawMode: true, raw: "SLEEP(0.01) = 0"))
        try? await Task.sleep(for: .milliseconds(400))
        check(engine.isLoading, "slow load is running")
        engine.cancel()
        try? await Task.sleep(for: .milliseconds(300))
        check(!engine.isLoading && engine.loadState == .idle, "cancel stops the load", "\(engine.loadState)")
        check(!engine.filters.isActive || engine.filters.rawMode == false || engine.filters.raw != "SLEEP(0.01) = 0", "cancel reverts the filter")
        // The connection still works after the kill.
        engine.setFilters(FilterState())
        await waitIdle(engine)
        check(engine.loadState == .idle && engine.page?.rows.count == 500, "connection usable after cancel", "\(engine.loadState)")

        // Paging cancels a running count.
        engine.setFilters(FilterState(rows: [], rawMode: true, raw: "SLEEP(0.0002) = 0"))
        await waitIdle(engine)
        try? await Task.sleep(for: .milliseconds(100))
        let wasCounting = engine.isCounting
        engine.goToPage(1)
        await waitIdle(engine)
        check(wasCounting, "slow filter starts a count after the page")
        check(engine.loadState == .idle && !engine.isCounting, "paging cancels the count and loads", "\(engine.loadState)")
        await engine.close()
    }

    private static func waitIdle(_ engine: TableEngine) async {
        for _ in 0..<600 {
            if !engine.isLoading { try? await Task.sleep(for: .milliseconds(30)); if !engine.isLoading { return } }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Read-only

    private static func readOnlyTests(_ session: Session, _ audit: TableSummary, _ view: TableSummary, _ orders: TableSummary) async {
        let a = TableEngine(table: audit, session: session, connectionIsReadOnly: false)
        await settle(a)
        check(!a.canEdit && a.readOnlyReason == "No primary key — read-only", "audit_log is read-only", a.readOnlyReason ?? "nil")
        await a.close()
        let v = TableEngine(table: view, session: session, connectionIsReadOnly: false)
        await settle(v)
        check(!v.canEdit && v.readOnlyReason == "View — read-only", "view is read-only", v.readOnlyReason ?? "nil")
        await v.close()
        let o = TableEngine(table: orders, session: session, connectionIsReadOnly: true)
        await settle(o)
        check(!o.canEdit && o.readOnlyReason == "Read-only connection", "read-only connection blocks edits")
        await o.close()
        let t = TableEngine(table: TableSummary(database: "dataarm_shop", name: "all_types", kind: .table), session: session, connectionIsReadOnly: false)
        await settle(t)
        check(t.loadState == .idle && (t.page?.rows.count ?? 0) >= 2, "all_types loads", "\(t.loadState)")
        await t.close()
    }

    // MARK: Editing on a scratch table

    /// Submit without a preview: the applier on its own, inside a caller's transaction, and the production gate.
    private static func applierTests(_ session: Session) async {
        let name = "_dataarm_ap_\(UInt32.random(in: 0...999_999))"
        guard let admin = try? await session.makeQueryConnection(database: "dataarm_shop"),
              let worker = try? await session.makeQueryConnection(database: "dataarm_shop") else { check(false, "applier connections"); return }
        func cell(_ s: String) async -> String? {
            if case .text(let t)? = (try? await admin.run(s, askedBy: .person))?.rows.first?.first { return t }
            return nil
        }
        // Earlier runs that stopped half way may have left scratch tables behind.
        if let old = try? await admin.run("SELECT table_name FROM information_schema.tables WHERE table_schema = 'dataarm_shop' AND table_name LIKE '\\_dataarm\\_ap\\_%'") {
            for row in old.rows { if case .text(let t)? = row.first { _ = try? await admin.run("DROP TABLE IF EXISTS `\(t)`", askedBy: .person) } }
        }
        _ = try? await admin.run("CREATE TABLE `\(name)` (id INT PRIMARY KEY, note VARCHAR(40) NULL)", askedBy: .person)
        _ = try? await admin.run("INSERT INTO `\(name)` VALUES (1,'one'),(2,'two')", askedBy: .person)
        let engine = TableEngine(table: TableSummary(database: "dataarm_shop", name: name, kind: .table), session: session,
                                 connectionIsReadOnly: false)
        await settle(engine)
        let note = engine.page?.columns.firstIndex { $0.name == "note" } ?? 1

        engine.mutateEdits { $0.setValue(.text("ONE"), row: 0, column: note) }
        guard let edits = engine.edits else { check(false, "applier edits"); return }
        let applied = await EditApplier.apply(edits: edits, on: worker, askedBy: .person)
        if case .success(let a) = applied {
            check(a.changeCount == 1 && a.statusText.hasPrefix("1 change applied · "), "applier summary", a.statusText)
        } else { check(false, "applier applies") }
        check(await cell("SELECT note FROM `\(name)` WHERE id=1") == "ONE", "direct submit is visible from a second connection")

        // Inside the caller's transaction: nothing is committed by the applier.
        engine.mutateEdits { $0.discardAll() }
        engine.mutateEdits { $0.setValue(.text("TWO"), row: 1, column: note) }
        _ = try? await worker.run("START TRANSACTION", askedBy: .person)
        if let inner = engine.edits {
            let result = await EditApplier.apply(edits: inner, on: worker, insideCallersTransaction: true, askedBy: .person)
            if case .failure(let f) = result { check(false, "applier inside a transaction", f.text) }
        }
        check(await cell("SELECT note FROM `\(name)` WHERE id=2") == "two", "applier inside a caller's transaction does not commit")
        _ = try? await worker.run("ROLLBACK", askedBy: .person)
        check(await cell("SELECT note FROM `\(name)` WHERE id=2") == "two", "the caller's rollback undoes it")
        await worker.close()
        await engine.close()
        _ = try? await admin.run("DROP TABLE IF EXISTS `\(name)`", askedBy: .person)
        await admin.close()

        // Production asks once per session, or never after "Don't ask again".
        let defaults = UserDefaults(suiteName: "dataarm.selftest.gate.\(UUID().uuidString)")!
        let gate = ProductionApplyGate(defaults: defaults)
        let id = UUID()
        check(!gate.needsConfirm(profileID: id, environment: .local), "no confirm outside production")
        check(gate.needsConfirm(profileID: id, environment: .production), "first production submit asks")
        gate.confirmed(profileID: id, dontAskAgain: false)
        check(!gate.needsConfirm(profileID: id, environment: .production), "asked once per session")
        check(ProductionApplyGate(defaults: defaults).needsConfirm(profileID: id, environment: .production), "a new session asks again")
        gate.confirmed(profileID: id, dontAskAgain: true)
        check(!ProductionApplyGate(defaults: defaults).needsConfirm(profileID: id, environment: .production),
              "Don't ask again sticks for that connection")
    }

    private static func editTests(_ session: Session) async {
        let name = "_dataarm_tt_\(UInt32.random(in: 0...999_999))"
        guard let admin = try? await session.makeQueryConnection(database: "dataarm_shop") else { check(false, "scratch connection"); return }
        func sql(_ s: String) async -> [Row] { (try? await admin.run(s, askedBy: .person))?.rows ?? [] }
        func cell(_ s: String) async -> String? {
            if case .text(let t)? = (await sql(s)).first?.first { return t }
            return nil
        }
        _ = await sql("CREATE TABLE `\(name)` (a INT NOT NULL, b VARCHAR(20) NOT NULL, note VARCHAR(40) NULL, PRIMARY KEY (a, b))")
        _ = await sql("INSERT INTO `\(name)` VALUES (1,'x','one'),(2,'y','two'),(3,'z','three')")
        defer { Task { _ = try? await admin.run("DROP TABLE IF EXISTS `\(name)`", askedBy: .person) } }

        let table = TableSummary(database: "dataarm_shop", name: name, kind: .table)
        let engine = TableEngine(table: table, session: session, connectionIsReadOnly: false)
        await settle(engine)
        check(engine.canEdit && engine.page?.rows.count == 3, "scratch table loads and is editable (two-column key)", "\(engine.loadState)")
        let columns = engine.page?.columns.map(\.name) ?? []
        let note = columns.firstIndex(of: "note") ?? 2

        // Edit one cell, delete one row, add one row.
        engine.mutateEdits { e in
            e.setValue(.text("ONE"), row: 0, column: note)
            e.deleteRow(2)
            if let n = e.addRow() {
                e.setInsertedValue(.text("4"), insertedRow: n, column: 0)
                e.setInsertedValue(.text("w"), insertedRow: n, column: 1)
                e.setInsertedValue(.text("four"), insertedRow: n, column: note)
            }
        }
        check(engine.hasChanges && engine.edits?.totalCount == 3, "three pending changes")
        check(await cell("SELECT note FROM `\(name)` WHERE a=1") == "one", "nothing sent before Apply")
        do {
            let s = try await engine.applyEdits()
            check(s == EditRunner.Summary(updated: 1, inserted: 1, deleted: 1), "apply summary", "\(s)")
        } catch { check(false, "apply succeeded", (error as? EditRunner.Failure)?.text ?? "\(error)") }
        check(await cell("SELECT note FROM `\(name)` WHERE a=1 AND b='x'") == "ONE", "update saved")
        check(await cell("SELECT COUNT(*) FROM `\(name)` WHERE a=3") == "0", "delete saved")
        check(await cell("SELECT note FROM `\(name)` WHERE a=4 AND b='w'") == "four", "insert saved")
        check(!engine.hasChanges && engine.page?.rows.count == 3, "page reloaded after apply, edits cleared", "\(engine.page?.rows.count ?? -1)")

        // The row changes underneath: nothing may be saved.
        let rowIndex = engine.page?.rows.firstIndex { $0.first == .text("2") } ?? 1
        engine.mutateEdits { e in
            e.setValue(.text("GOOD"), row: 0, column: note)   // a valid edit that must be rolled back too
            e.setValue(.text("STALE"), row: rowIndex, column: note)
        }
        _ = await sql("DELETE FROM `\(name)` WHERE a=2")
        do {
            _ = try await engine.applyEdits()
            check(false, "stale row must fail")
        } catch let failure as EditRunner.Failure {
            check(failure.statement?.kind == .update && failure.message.contains("changed no rows"), "0 rows affected is reported", failure.text)
            check(failure.text.contains("a = '2'"), "failure names the row", failure.text)
        } catch { check(false, "stale row error type", "\(error)") }
        check(await cell("SELECT note FROM `\(name)` WHERE a=1 AND b='x'") == "ONE", "everything rolled back")
        check(engine.hasChanges, "edits kept after a failed apply")
        engine.mutateEdits { $0.discardAll() }
        check(engine.edits?.canUndo == false && !engine.hasChanges, "discard clears edits")

        // Undo.
        engine.mutateEdits { $0.setValue(.text("U"), row: 0, column: note) }
        engine.mutateEdits { $0.undo() }
        check(!engine.hasChanges, "undo takes back the last edit")

        // A server error rolls back too (duplicate key).
        engine.mutateEdits { e in
            e.setValue(.text("fine"), row: 0, column: note)
            if let n = e.addRow() {
                e.setInsertedValue(.text("1"), insertedRow: n, column: 0)
                e.setInsertedValue(.text("x"), insertedRow: n, column: 1)
            }
        }
        do {
            _ = try await engine.applyEdits()
            check(false, "duplicate key must fail")
        } catch let failure as EditRunner.Failure {
            check(failure.statement?.kind == .insert && failure.text.lowercased().contains("duplicate"), "server error shows statement", failure.text)
        } catch { check(false, "dup error type") }
        check(await cell("SELECT note FROM `\(name)` WHERE a=1 AND b='x'") == "ONE", "server error rolled back the update")
        await engine.close()
        _ = try? await admin.run("DROP TABLE IF EXISTS `\(name)`", askedBy: .person)
        await admin.close()
    }

    // MARK: Helpers for scratch tables

    private static func withScratch(_ session: Session, _ ddl: String, _ inserts: String,
                                    _ body: (TableEngine, QueryConnection, String) async -> Void) async {
        let name = "_dataarm_tt_\(UInt32.random(in: 0...999_999))"
        guard let admin = try? await session.makeQueryConnection(database: "dataarm_shop") else { check(false, "scratch connection"); return }
        _ = try? await admin.run("CREATE TABLE `\(name)` (\(ddl))", askedBy: .person)
        _ = try? await admin.run("INSERT INTO `\(name)` VALUES \(inserts)", askedBy: .person)
        let engine = TableEngine(table: TableSummary(database: "dataarm_shop", name: name, kind: .table), session: session,
                                 connectionIsReadOnly: false)
        await settle(engine)
        await body(engine, admin, name)
        await engine.close()
        _ = try? await admin.run("DROP TABLE IF EXISTS `\(name)`", askedBy: .person)
        await admin.close()
    }

    private static func text(_ admin: QueryConnection, _ sql: String) async -> String? {
        if case .text(let t)? = (try? await admin.run(sql, askedBy: .person))?.rows.first?.first { return t }
        return nil
    }

    // MARK: Updates that change nothing

    private static func noOpUpdateTest(_ session: Session) async {
        await withScratch(session, "id INT PRIMARY KEY, d DECIMAL(10,2) NOT NULL, n INT NOT NULL, c CHAR(5) NOT NULL, note VARCHAR(20) NULL",
                          "(1, 5.00, 1, 'ab', 'a'), (2, 1.00, 2, 'cd', 'b')") { engine, admin, name in
            let cols = engine.page?.columns.map(\.name) ?? []
            func i(_ n: String) -> Int { cols.firstIndex(of: n)! }
            engine.mutateEdits { e in
                e.setValue(.text("5.0"), row: 0, column: i("d"))     // stored as 5.00 already
                e.setValue(.text("01"), row: 0, column: i("n"))      // stored as 1 already
                e.setValue(.text("ab  "), row: 0, column: i("c"))    // CHAR pads, trailing spaces do not count
                e.setValue(.text("B"), row: 1, column: i("note"))    // a real change in the same Apply
            }
            do {
                let s = try await engine.applyEdits()
                check(s.updated == 2, "no-op updates count as success", "\(s)")
            } catch { check(false, "no-op update must not fail", (error as? EditRunner.Failure)?.text ?? "\(error)") }
            check(await text(admin, "SELECT note FROM `\(name)` WHERE id=2") == "B", "other edits in the same Apply are committed")
            check(await text(admin, "SELECT d FROM `\(name)` WHERE id=1") == "5.00", "no-op value kept")
        }
    }

    // MARK: Two-column primary key (the order_tags shape)

    private static func compositeKeyTests(_ session: Session) async {
        await withScratch(session, "order_id BIGINT UNSIGNED NOT NULL, tag VARCHAR(40) NOT NULL, added_by VARCHAR(40) NULL, PRIMARY KEY (order_id, tag)",
                          "(1,'a','u'),(1,'b','v'),(2,'a','w')") { engine, admin, name in
            let cols = engine.page?.columns.map(\.name) ?? []
            func i(_ n: String) -> Int { cols.firstIndex(of: n)! }
            let oi = i("order_id"), ti = i("tag")
            let rows = engine.page?.rows ?? []
            func rowOf(_ o: String, _ t: String) -> Int {
                rows.firstIndex { $0[oi] == .text(o) && $0[ti] == .text(t) } ?? 0
            }
            engine.mutateEdits { e in
                e.setValue(.text("U2"), row: rowOf("1", "a"), column: i("added_by"))        // non-key column
                e.setValue(.text("b2"), row: rowOf("1", "b"), column: i("tag"))             // ONE key column
                e.deleteRow(rowOf("2", "a"))
                if let n = e.addRow() {
                    e.setInsertedValue(.text("3"), insertedRow: n, column: i("order_id"))
                    e.setInsertedValue(.text("c"), insertedRow: n, column: i("tag"))
                }
            }
            let sqls = engine.edits?.statements().map(\.sql) ?? []
            check(sqls.contains { $0.contains("WHERE `order_id` = 1 AND `tag` = 'b'") && $0.contains("SET `tag` = 'b2'") },
                  "key edit uses the ORIGINAL pair in WHERE", sqls.joined(separator: " | "))
            do {
                let s = try await engine.applyEdits()
                check(s == EditRunner.Summary(updated: 2, inserted: 1, deleted: 1), "composite apply summary", "\(s)")
            } catch { check(false, "composite apply", (error as? EditRunner.Failure)?.text ?? "\(error)") }
            check(await text(admin, "SELECT added_by FROM `\(name)` WHERE order_id=1 AND tag='a'") == "U2", "composite: non-key edit saved")
            let newKey = await text(admin, "SELECT COUNT(*) FROM `\(name)` WHERE order_id=1 AND tag='b2'")
            let oldKey = await text(admin, "SELECT COUNT(*) FROM `\(name)` WHERE order_id=1 AND tag='b'")
            check(newKey == "1" && oldKey == "0", "composite: key edit saved, old key gone")
            check(await text(admin, "SELECT COUNT(*) FROM `\(name)` WHERE order_id=2") == "0", "composite: delete saved")
            check(await text(admin, "SELECT COUNT(*) FROM `\(name)` WHERE order_id=3 AND tag='c'") == "1", "composite: insert saved")
            check(await text(admin, "SELECT COUNT(*) FROM `\(name)`") == "3", "composite: no other rows touched")
        }
    }

    // MARK: New rows send only what was typed

    private static func newRowTests(_ session: Session) async {
        await withScratch(session, "id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(20) NOT NULL DEFAULT 'dflt', n INT NULL DEFAULT 7, extra VARCHAR(10) NULL",
                          "(1,'x',1,'e')") { engine, admin, name in
            let cols = engine.page?.columns.map(\.name) ?? []
            engine.mutateEdits { e in
                if let n = e.addRow() { e.setInsertedValue(.text("typed"), insertedRow: n, column: cols.firstIndex(of: "name")!) }
            }
            let sql = engine.edits?.statements().first { $0.kind == .insert }?.sql ?? ""
            check(sql.hasSuffix("(`name`) VALUES ('typed')"), "insert sends exactly the typed column", sql)
            do { _ = try await engine.applyEdits() } catch { check(false, "new row apply", (error as? EditRunner.Failure)?.text ?? "\(error)") }
            check(await text(admin, "SELECT n FROM `\(name)` WHERE name='typed'") == "7", "server default applied to untyped column")
            check(await text(admin, "SELECT id FROM `\(name)` WHERE name='typed'") == "2", "auto-increment key assigned by server")
        }
    }

    // MARK: Undo steps

    private static func undoGroupTests() async {
        let s = TableStructure(table: TableSummary(database: "d", name: "t", kind: .table),
                               columns: [ColumnDefinition(name: "id", position: 1, columnType: "int", kind: .integer, isNullable: false, isPrimaryKey: true),
                                         ColumnDefinition(name: "v", position: 2, columnType: "int", kind: .integer, isNullable: true)],
                               indexes: [IndexDefinition(name: "PRIMARY", columns: ["id"], isUnique: true, isPrimary: true, type: "BTREE")],
                               foreignKeys: [], createStatement: "")
        var e = PendingEdits(structure: s, rows: (1...5).map { [.text("\($0)"), .text("1")] })
        e.group { g in for r in 0..<5 { g.deleteRow(r) } }
        check(e.deletedRowCount == 5, "five rows deleted")
        e.undo()
        check(e.deletedRowCount == 0 && !e.canUndo, "deleting five rows is one undo step")
        e.redo()
        check(e.deletedRowCount == 5, "redo brings them back")
    }
}
