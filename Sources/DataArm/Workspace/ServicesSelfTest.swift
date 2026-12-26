import AppKit
import DataArmCore

/// `--selftest-services`: the Services log, History tagging, unread-error flag, busy flags. Docker database only.
@MainActor
enum ServicesSelfTest {
    private static var total = 0, failures = 0

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await runAll()
            print(failures == 0 ? "services selftest: all \(total) checks passed" : "services selftest: \(failures) of \(total) failed")
            fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) — \(detail())") }
        fflush(stdout)
    }

    private static func wait(_ s: Double = 6, until c: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !c() {
            if ContinuousClock.now - start > .seconds(s) { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    static func runAll() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-services-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppServices(options: LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path]))
        AppServices.shared = app
        QueryStores.directoryOverride = dir
        QueryStores.preferencesOverride = app.preferences
        QueryStores.reset()
        let p = ConnectionProfile(name: "dev-docker", group: nil, environment: .local, color: .green, host: "127.0.0.1", port: 33306,
                                  user: "root", database: "dataarm_shop", tls: .preferred, readOnly: false)
        let wc = WorkspaceWindowController()
        _ = wc.window
        guard let dev = try? await LiveConnection.open(p, secrets: InMemorySecretStore(), password: "dataarm") else {
            check("open the Docker database", false); return
        }
        wc.adopt(dev)
        _ = await wait { dev.schema.state == .loaded }
        let model = wc.services
        guard let customers = dev.schema.tables.first(where: { $0.name == "customers" }) else { check("customers exists", false); return }
        let log = { model.logs[dev.id] }

        wc.debugOpenTable(customers, connection: dev.id)
        _ = await wait { log()?.entries.contains { $0.kind == .table && $0.duration != nil } == true }
        check("opening a table logs its SELECT in a session named after it",
              log()?.entries.contains { $0.kind == .table && $0.sql.contains("customers") } == true
              && log()?.sessions.values.contains { $0.label == "customers" } == true)

        guard let tab = wc.tabContents.compactMap({ $0 as? TableTab }).first else { check("table tab", false); return }
        tab.engine.setSort(column: "id", ascending: false, additive: false)
        _ = await wait { log()?.entries.contains { $0.sql.contains("DESC") && $0.duration != nil } == true }
        check("sorting logs the ORDER BY ... DESC statement", log()?.entries.contains { $0.sql.contains("ORDER BY") && $0.sql.contains("DESC") } == true)
        let history = QueryStores.history(for: dev.id)
        try? await Task.sleep(for: .milliseconds(500))
        let rows = await history.recent()
        check("the sort is saved to History, tagged with the table",
              rows.contains { $0.sql.contains("DESC") && $0.source == "table: customers" })

        var bad = FilterState(); bad.rawMode = true; bad.raw = "no_such_column = 1"
        tab.engine.setFilters(bad)
        _ = await wait { log()?.unreadError == true }
        check("a failing WHERE logs an error and sets the unread flag", log()?.unreadError == true && log()?.entries.contains { $0.isError } == true)
        wc.toggleServices(nil)
        check("opening the panel clears the unread flag", log()?.unreadError == false)

        let panel = wc.debugServices
        panel?.rebuild()
        let hidden = panel?.debugText.contains("information_schema") == false
        panel?.showInternal = true
        let shown = log()?.entries.contains { $0.isInternal } == true && panel?.debugText.contains("information_schema") == true
        check("internal statements hidden by default, shown with the toggle", hidden && shown)
        panel?.showInternal = false

        let console = try? await dev.session.makeQueryConnection(database: "dataarm_shop", label: "console", kind: .console)
        let source = console?.identity.source
        let slow = Task { _ = try? await console?.run("SELECT SLEEP(1)") }
        let sawBusy = await wait(2) { source.map { model.busySources.contains($0) } == true }
        await slow.value
        _ = await wait { model.busySources.isEmpty }
        check("a slow statement is busy while it runs and idle after", sawBusy && model.busySources.isEmpty)

        model.clear(connection: dev.id, source: nil)
        check("Clear empties the log", log()?.entries.isEmpty == true)
    }
}
