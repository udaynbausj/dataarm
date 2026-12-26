import AppKit
import DataArmCore

/// Part of `--selftest-query`: the Plan tab. Runs against the Docker database only.
@MainActor
enum PlanSelfTest {
    static func run(tab: QueryTab, roTab: QueryTab) async {
        func check(_ n: String, _ ok: Bool, _ d: String = "") { QuerySelfTest.check(n, ok, d) }
        func explain(_ sql: String, analyze: Bool = false, on t: QueryTab = tab) async {
            QuerySelfTest.setText(t, sql)
            t.explain(analyze: analyze)
            _ = await t.runTask?.value
        }
        // A join: eq_ref lookups, a nested loop, a sort.
        await explain("SELECT o.id, c.email FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.id < 100 ORDER BY c.email;")
        let kinds = Set(tab.planView.plan?.nodes.map(\.kind) ?? [])
        check("plan: join gives table accesses, a nested loop and a sort", kinds.isSuperset(of: [.tableAccess, .nestedLoop, .sort]) && !tab.planView.isHidden,
              "\(kinds) \(tab.planView.statementText) \(tab.planView.rawText.prefix(300))")
        check("plan: raw view shows the JSON", tab.planView.rawText.contains("\"query_block\""))
        _ = await tab.planClassicTask?.value
        check("plan: the classic EXPLAIN table is read beside the JSON", tab.planView.classicTSV.hasPrefix("id\tselect_type") && tab.planView.rawKind == .table,
              String(tab.planView.classicTSV.prefix(60)))
        check("plan: no extra result tab for the classic EXPLAIN", tab.items.filter { $0.title == "Plan" }.count == 1)
        check("plan: aliases resolve to their tables", tab.planView.plan?.nodes.contains { $0.alias == "o" && $0.table == "orders" } == true)
        check("plan: the diagram opens at 100%", tab.planView.diagram.scale == 1)
        check("plan: the diagram stays inside its own area", tab.planView.diagram.clipsToBounds)
        if let n = tab.planView.plan?.nodes.first(where: { $0.alias == "c" }) {
            check("plan: a real table can be opened", tab.planView.resolvedTable(for: n).name == "customers")
        }
        let temp = PlanNode(kind: .tableAccess)
        var derived = temp; derived.table = "<derived2>"
        check("plan: a derived table cannot be opened and says why", tab.planView.resolvedTable(for: derived).name == nil && tab.planView.resolvedTable(for: derived).why != nil)
        tab.planView.apply(.tree)
        tab.planView.apply(.diagram)
        check("plan: switching views keeps the plan", tab.planView.plan != nil && tab.planView.mode == .diagram)

        // A full scan: the finding points at the scan node.
        await explain("SELECT * FROM orders WHERE status = 'PAID';")
        let scan = tab.planView.plan?.nodes.first { $0.accessType == .all }
        let f = tab.planView.findings.first { $0.title.hasPrefix("Full table scan") }
        check("plan: full scan finding points at the scan", scan != nil && f?.nodeID == scan?.id, "\(String(describing: f))")
        if let id = scan?.id {
            tab.planView.select(nodeID: id)
            check("plan: selecting a node fills the detail panel", tab.planView.selectedNodeID == id)
        }

        // UPDATE on a read-only connection: explain is allowed? Plain EXPLAIN of a write is refused by StatementCheck on
        // read-only tabs only when it could run it; here we check the model rule and that the row is untouched.
        // Plain EXPLAIN of an UPDATE is allowed, also read-only, and changes nothing.
        let before = await rowValue(tab)
        await explain("UPDATE orders SET quantity = 77 WHERE id = 1;", on: roTab)
        let after = await rowValue(tab)
        check("plan: EXPLAIN of an UPDATE is allowed on a read-only connection and changes nothing",
              roTab.planView.plan?.nodes.contains { $0.writeTarget == "UPDATE" } == true && before == after && after != "77", "\(before) \(after)")
        check("plan: explain analyze is refused for UPDATE", QueryTab.explainSQL(for: "UPDATE orders SET quantity = 9 WHERE id = 1", analyze: true) == nil)
        check("plan: explain analyze is refused for WITH ... DELETE and SELECT ... FOR UPDATE", QueryTab.explainSQL(for: "WITH x AS (SELECT 1) DELETE FROM orders", analyze: true) == nil
              && QueryTab.explainSQL(for: "SELECT * FROM orders FOR UPDATE", analyze: true) == nil)
        check("plan: explain analyze is SELECT only and needs a confirmation", QueryTab.explainSQL(for: "SELECT 1", analyze: true) == "EXPLAIN ANALYZE SELECT 1"
              && QueryTab.explainNeedsConfirmation(analyze: true) && !QueryTab.explainNeedsConfirmation(analyze: false))

        // The editor menu targets the selection, else the caret statement.
        let titles = tab.editorContextMenuItems().map(\.title)
        check("plan: editor menu has Execute, Explain Plan and Explain Analyze", titles.contains("Execute") && titles.contains("Explain Plan") && titles.contains("Explain Analyze…"))
        let text = "SELECT 1 FROM customers; SELECT 2 FROM products;"
        QuerySelfTest.setText(tab, text, caret: 5)
        let atCaret = tab.statementsForExplain()?.text
        tab.editor.selectedRange = (text as NSString).range(of: "SELECT 2 FROM products")
        let selected = tab.statementsForExplain()?.text
        check("plan: explain targets the caret statement, else the selection", atCaret == "SELECT 1 FROM customers" && selected == "SELECT 2 FROM products", "\(String(describing: atCaret)) / \(String(describing: selected))")
    }

    private static func rowValue(_ tab: QueryTab) async -> String {
        QuerySelfTest.setText(tab, "SELECT quantity FROM orders WHERE id = 1;")
        tab.run(.current)
        _ = await tab.runTask?.value
        if case .rows(let r)? = tab.items.last?.outcome, case .text(let t)? = r.rows.first?.first { return t }
        return "?"
    }
}
