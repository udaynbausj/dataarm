import AppKit
import DataArmCore

/// Hidden flags for looking at the tools in screenshot runs (they need `--open-test-connection`):
///
/// - `--open-processes`: opens the Process List with two long statements running and a few made-up slow rows.
///   `--select-process`: also selects the first long statement.
/// - `--open-metrics-demo`: opens the Metrics tab on a seeded demo board of every widget kind.
///   Add `--metrics-edit`, `--metrics-editor`, `--metrics-error`, `--metrics-inputs` to see more.
@MainActor
enum ToolsDebug {
    static func installIfRequested() {
        let args = CommandLine.arguments
        guard args.contains("--open-processes") || args.contains("--open-metrics-demo") else { return }
        Task {
            var workspace: WorkspaceWindowController?
            for _ in 0..<100 {
                workspace = AppServices.shared?.workspaces.values.first
                if workspace != nil { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let workspace else { return }
            if args.contains("--open-processes") { await openProcesses(workspace, select: args.contains("--select-process")) }
            if args.contains("--open-metrics-demo") { await openMetrics(workspace) }
        }
    }

    private static func openProcesses(_ wc: WorkspaceWindowController, select: Bool) async {
        // Two statements that run for a while, on connections that count as this app's.
        for seconds in [40, 33] {
            if let c = try? await wc.session.makeQueryConnection() {
                await OwnConnections.shared.add(await c.connectionID)
                Task { _ = try? await c.run("SELECT SLEEP(\(seconds)), o.status FROM orders o WHERE o.id < 3") }
            }
        }
        ProcessListModel.debugRows = [
            ProcessRow(id: 91_001, user: "report", host: "10.0.4.17:51234", database: "dataarm_shop", command: "Query", seconds: 75,
                       state: "Sending data",
                       info: "SELECT c.country, COUNT(*)\nFROM customers c\nJOIN orders o ON o.customer_id = c.id\nGROUP BY c.country"),
            ProcessRow(id: 91_002, user: "app", host: "10.0.4.9:40022", database: "dataarm_shop", command: "Query", seconds: 24,
                       state: "Copying to tmp table", info: "SELECT * FROM audit_log ORDER BY created_at DESC"),
            ProcessRow(id: 91_003, user: "app", host: "10.0.4.9:40023", database: "dataarm_shop", command: "Sleep", seconds: 300),
        ]
        let tab = wc.showProcessList()
        try? await Task.sleep(for: .milliseconds(1500))
        if select { tab.debugSelect(containing: "SLEEP(40)") }
    }

    private static func openMetrics(_ wc: WorkspaceWindowController) async {
        let args = CommandLine.arguments
        let status = "SELECT status, COUNT(*) AS orders, SUM(quantity) AS units FROM orders GROUP BY status ORDER BY 2 DESC"
        var widgets: [MetricsWidget] = [
            MetricsWidget(title: "Total orders", kind: .scoreboard,
                          sql: "SELECT COUNT(*) AS total, 'all time' AS note FROM orders", refreshSeconds: 30,
                          mapping: WidgetMapping(score: "total", detail: "note"),
                          layout: WidgetLayout(column: 0, row: 0, width: 3, height: 2)),
            MetricsWidget(title: "Open orders", kind: .scoreboard,
                          sql: "SELECT COUNT(*) AS open_orders, 'pending or paid' AS note FROM orders WHERE status IN ('PENDING', 'PAID')",
                          refreshSeconds: 30, mapping: WidgetMapping(score: "open_orders", detail: "note"),
                          layout: WidgetLayout(column: 3, row: 0, width: 3, height: 2)),
            MetricsWidget(title: "Orders and units by status", kind: .bar, sql: status, refreshSeconds: 30,
                          mapping: WidgetMapping(x: "status", y: ["orders", "units"]),
                          layout: WidgetLayout(column: 6, row: 0, width: 6, height: 3)),
            MetricsWidget(title: "Share of orders by status", kind: .pie,
                          sql: "SELECT status, COUNT(*) AS orders FROM orders GROUP BY status", refreshSeconds: 60,
                          mapping: WidgetMapping(label: "status", value: "orders"),
                          layout: WidgetLayout(column: 0, row: 2, width: 6, height: 4)),
            MetricsWidget(title: "Orders per day, last 30 days of data", kind: .line,
                          sql: "SELECT DATE(placed_at) AS day, COUNT(*) AS orders FROM orders "
                              + "WHERE placed_at >= (SELECT MAX(placed_at) - INTERVAL 30 DAY FROM orders) "
                              + "GROUP BY DATE(placed_at) ORDER BY 1",
                          refreshSeconds: 60, mapping: WidgetMapping(x: "day", y: ["orders"]),
                          layout: WidgetLayout(column: 6, row: 3, width: 6, height: 3)),
            MetricsWidget(title: "Latest orders", kind: .table,
                          sql: "SELECT id, customer_id, product_id, quantity, status, placed_at FROM orders "
                              + "WHERE ($status = 'ALL' OR status = $status) ORDER BY id DESC LIMIT 20",
                          refreshSeconds: 30, layout: WidgetLayout(column: 0, row: 6, width: 12, height: 4)),
        ]
        if args.contains("--metrics-error") {
            widgets.append(MetricsWidget(title: "Broken query", kind: .table, sql: "SELECT * FROM missing_table", refreshSeconds: 30,
                                         layout: WidgetLayout(column: 0, row: 10, width: 6, height: 3)))
        }
        let input = BoardInput(name: "status", label: "Status", kind: .choice(["ALL", "PAID", "PENDING", "SHIPPED", "CANCELLED"]),
                               defaultValue: "ALL")
        let board = MetricsBoard(name: "Shop overview", widgets: widgets, inputs: [input])
        _ = try? await MetricsStores.store.add(board)
        let tab = wc.showMetrics()
        try? await Task.sleep(for: .milliseconds(2500))
        if args.contains("--metrics-edit") {
            tab.debugModel.editing = true
            tab.debugSelectWidget(at: 2)
        }
        if args.contains("--metrics-editor") {
            tab.debugEditFirstWidget(widgetIndex: 2)
        }
        if args.contains("--metrics-scroll") { tab.debugScrollToBottom() }
        if args.contains("--metrics-dump") { tab.debugDump() }
    }
}
