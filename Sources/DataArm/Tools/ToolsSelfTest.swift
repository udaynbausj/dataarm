import AppKit
import DataArmCore

/// `--selftest-tools`: runs the process list and the widget runner against the Docker database (port 33306 only)
/// and prints PASS / FAIL. No window is made and nothing comes to the front.
@MainActor
enum ToolsSelfTest {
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
        fflush(stdout)
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: [UUID: WidgetResult] = [:]
        private var started: [UUID: Int] = [:]
        func handle(_ e: RunnerEvent) {
            lock.withLock {
                switch e {
                case .started(let id): started[id, default: 0] += 1
                case .updated(let r): latest[r.widgetID] = r
                }
            }
        }
        func result(_ id: UUID) -> WidgetResult? { lock.withLock { latest[id] } }
        func starts(_ id: UUID) -> Int { lock.withLock { started[id] ?? 0 } }
    }

    private static func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private static func runAll() async {
        let profile = ConnectionProfile(name: "selftest", group: nil, environment: .local, color: .green,
                                        host: "127.0.0.1", port: 33306, user: "root", database: "dataarm_shop",
                                        tls: .preferred, readOnly: false)
        let session = Session(profile: profile, password: "dataarm")
        do { try await session.open() } catch {
            check(false, "connect to Docker MySQL", error.dataArmMessage)
            return
        }
        await processListTests(session)
        await sampleBoardTests(session)
        await timeLimitTest(session)
        await overlapTest(session)
        await session.close()
    }

    // MARK: Process list

    private static func processListTests(_ session: Session) async {
        do {
            let reader = try await session.makeQueryConnection()
            let victim = try await session.makeQueryConnection()
            let victimID = await victim.connectionID
            let sleeper = Task { try await victim.run("SELECT SLEEP(20)") }
            var row: ProcessRow?
            for _ in 0..<40 {
                let snap = try await ProcessList.fetch(on: reader, session: session)
                if let r = snap.rows.first(where: { $0.id == victimID && $0.info == "SELECT SLEEP(20)" }) { row = r; break }
                try await Task.sleep(for: .milliseconds(100))
            }
            check(row != nil, "process list sees the sleeping query")
            check(row?.user == "root" && row?.database == "dataarm_shop" && row?.command == "Query",
                  "process row fields", "\(String(describing: row))")
            let results = try await ProcessList.kill(ids: [victimID], mode: .query, on: reader, readOnly: false, askedBy: .person)
            check(results.first?.succeeded == true, "KILL QUERY accepted", "\(results)")
            _ = try? await sleeper.value
            let after = try await ProcessList.fetch(on: reader, session: session)
            check(after.rows.first { $0.id == victimID }?.info == nil, "killed query is gone from the list")
            let ok = try await victim.run("SELECT 1")
            check(ok.rows == [[.text("1")]], "the killed connection still works")
            await reader.close()
            await victim.close()
        } catch {
            check(false, "process list tests", error.dataArmMessage)
        }
    }

    // MARK: Runner

    private static func sampleBoardTests(_ session: Session) async {
        let events = Collector()
        let runner = WidgetRunner(session: session, onEvent: { events.handle($0) })
        let board = MetricsBoard.sampleServerOverview()
        await runner.configure(widgets: board.widgets, inputs: board.inputs, values: [:])
        await runner.start()
        let done = await waitFor(20) { board.widgets.allSatisfy { events.result($0.id)?.lastUpdated != nil } }
        check(done, "sample board: every widget finished")
        for w in board.widgets {
            let r = events.result(w.id)
            check(r?.error == nil && r?.rows.isEmpty == false, "sample widget \"\(w.title)\" returns data", r?.error ?? "no rows")
        }
        await runner.close()
    }

    private static func timeLimitTest(_ session: Session) async {
        let events = Collector()
        let runner = WidgetRunner(session: session, onEvent: { events.handle($0) })
        let slow = MetricsWidget(title: "slow", kind: .table, sql: "SELECT SLEEP(20) AS slept", refreshSeconds: 5)
        let fast = MetricsWidget(title: "fast", kind: .table, sql: "SELECT 1 AS one")
        await runner.configure(widgets: [slow], inputs: [], values: [:])
        let begin = Date()
        await runner.start()
        let stopped = await waitFor(12) { events.result(slow.id)?.error != nil }
        let took = Date().timeIntervalSince(begin)
        check(stopped && took < 8, "time limit (min of refresh and 30 s) stops a slow widget", "took \(took) s")
        await runner.configure(widgets: [fast], inputs: [], values: [:])
        await runner.refresh(fast.id)
        let ok = await waitFor(5) { events.result(fast.id)?.rows == [[.text("1")]] }
        check(ok, "the runner's connection still works after a time limit stop")
        await runner.close()
    }

    private static func overlapTest(_ session: Session) async {
        let events = Collector()
        let runner = WidgetRunner(session: session, onEvent: { events.handle($0) })
        // Two widgets that each take 4.4 s on a 5 s refresh: the second always waits in the queue
        // when its next tick arrives, so that tick is skipped rather than stacked.
        let a = MetricsWidget(title: "a", kind: .table, sql: "SELECT SLEEP(4.4) AS a", refreshSeconds: 5)
        let b = MetricsWidget(title: "b", kind: .table, sql: "SELECT SLEEP(4.4) AS b", refreshSeconds: 5)
        await runner.configure(widgets: [a, b], inputs: [], values: [:])
        await runner.start()
        let probe = try? await session.makeQueryConnection()
        var peak = 0
        let begin = Date()
        while Date().timeIntervalSince(begin) < 13, let probe {
            if let rows = try? await probe.run(
                "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO LIKE 'SELECT%SLEEP(4.4)%' AND ID <> CONNECTION_ID()"),
               case .text(let s)? = rows.rows.first?.first, let n = Int(s) { peak = max(peak, n) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let skipped = (events.result(a.id)?.skippedTicks ?? 0) + (events.result(b.id)?.skippedTicks ?? 0)
        check(peak == 1, "runner never has two runs on the server at once", "peak \(peak)")
        check(skipped >= 1, "a tick that finds its widget still queued is skipped and counted", "skipped \(skipped)")
        await runner.close()
        await probe?.close()
    }
}
