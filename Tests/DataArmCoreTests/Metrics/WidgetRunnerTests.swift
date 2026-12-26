import Foundation
import Testing
@testable import DataArmCore

/// Collects runner events from any thread.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [UUID: Int] = [:]
    private var latest: [UUID: WidgetResult] = [:]
    private var updates: [UUID: Int] = [:]

    func handle(_ e: RunnerEvent) {
        lock.withLock {
            switch e {
            case .started(let id): started[id, default: 0] += 1
            case .updated(let r): latest[r.widgetID] = r; updates[r.widgetID, default: 0] += 1
            }
        }
    }
    func started(_ id: UUID) -> Int { lock.withLock { started[id] ?? 0 } }
    func result(_ id: UUID) -> WidgetResult? { lock.withLock { latest[id] } }
}

private func waitUntil(_ timeout: Duration = .seconds(10), _ condition: () async -> Bool) async -> Bool {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < timeout {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
}

@Suite(.enabled(if: TestDB.available), .serialized)
struct WidgetRunnerTests {
    private func widget(_ sql: String, kind: WidgetKind = .table, refresh: Int? = nil, mapping: WidgetMapping = WidgetMapping()) -> MetricsWidget {
        MetricsWidget(title: "t", kind: kind, sql: sql, refreshSeconds: refresh, mapping: mapping)
    }

    private func runner(_ session: Session, _ events: Events, timing: WidgetRunner.Timing = .init()) -> WidgetRunner {
        WidgetRunner(session: session, timing: timing, onEvent: { events.handle($0) })
    }

    @Test func runsAWidgetAndCapsRows() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events)
        let table = widget("SELECT * FROM orders")
        let chart = widget("SELECT id, quantity FROM orders", kind: .bar, mapping: WidgetMapping(x: "id", y: ["quantity"]))
        let score = widget("SELECT COUNT(*) AS n FROM orders", kind: .scoreboard, mapping: WidgetMapping(score: "n"))
        await r.configure(widgets: [table, chart, score], inputs: [], values: [:])
        await r.start()
        #expect(await waitUntil { events.result(table.id)?.lastUpdated != nil && events.result(chart.id)?.lastUpdated != nil
            && events.result(score.id)?.lastUpdated != nil })
        #expect(events.result(table.id)?.rows.count == 5_000)
        #expect(events.result(table.id)?.truncated == true)
        #expect(events.result(chart.id)?.rows.count == 2_000)
        #expect(events.result(chart.id)?.truncated == true)
        #expect(events.result(score.id)?.rows == [[.text("300000")]])
        #expect(events.result(score.id)?.truncated == false)
        await r.close()
        await session.close()
    }

    @Test func neverOverlapsAndCountsSkippedTicks() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events, timing: .init(intervalOverride: .milliseconds(300), timeLimitOverride: .seconds(10)))
        let slow = widget("SELECT SLEEP(1.4) AS slept", refresh: 5)
        await r.configure(widgets: [slow], inputs: [], values: [:])
        await r.start()

        let probe = try await session.makeQueryConnection()
        var peak = 0
        let begin = ContinuousClock.now
        while ContinuousClock.now - begin < .seconds(4.5) {
            let rows = try await probe.run(
                "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO LIKE 'SELECT%SLEEP(1.4)%' AND ID <> CONNECTION_ID()")
            if case .text(let s) = rows.rows[0][0], let n = Int(s) { peak = max(peak, n) }
            try await Task.sleep(for: .milliseconds(60))
        }
        #expect(peak == 1, "peak concurrent runs on the server: \(peak)")
        let result = try #require(events.result(slow.id))
        #expect(result.skippedTicks >= 3, "skipped \(result.skippedTicks)")
        #expect(result.error == nil)
        #expect(events.started(slow.id) <= 4)
        await r.close()
        await session.close()
    }

    @Test func timeLimitCancelsAndTheConnectionStillWorks() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events, timing: .init(timeLimitOverride: .milliseconds(500)))
        let slow = widget("SELECT SLEEP(8) AS slept")
        let fast = widget("SELECT 1 AS one")
        await r.configure(widgets: [slow], inputs: [], values: [:])
        await r.start()
        let begin = ContinuousClock.now
        #expect(await waitUntil { events.result(slow.id)?.error != nil })
        let took = ContinuousClock.now - begin
        #expect(took < .seconds(3), "took \(took)")
        #expect(events.result(slow.id)?.error?.contains("stopped") == true)

        // Same connection, next widget.
        await r.configure(widgets: [slow, fast], inputs: [], values: [:])
        await r.refresh(fast.id)
        #expect(await waitUntil { events.result(fast.id)?.lastUpdated != nil })
        #expect(events.result(fast.id)?.rows == [[.text("1")]])

        // The sleeping statement is gone from the server.
        let probe = try await session.makeQueryConnection()
        let left = try await probe.run(
            "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO LIKE 'SELECT%SLEEP(8)%' AND ID <> CONNECTION_ID()")
        #expect(left.rows == [[.text("0")]])
        await r.close()
        await session.close()
    }

    @Test func pauseStopsTicksAndResumeRefreshesAtOnce() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events, timing: .init(intervalOverride: .milliseconds(300)))
        let w = widget("SELECT 1 AS one", refresh: 5)
        await r.configure(widgets: [w], inputs: [], values: [:])
        await r.start()
        #expect(await waitUntil { events.started(w.id) >= 3 })
        await r.pause()
        try await Task.sleep(for: .milliseconds(400))
        let frozen = events.started(w.id)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(events.started(w.id) == frozen)
        #expect(await r.isPaused)
        await r.resume()
        #expect(await waitUntil(.seconds(1)) { events.started(w.id) > frozen })
        await r.close()
        await session.close()
    }

    @Test func stopsAutoRefreshAfterThreeFailuresUntilManualRefresh() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events, timing: .init(intervalOverride: .milliseconds(300)))
        let bad = widget("SELECT * FROM no_such_table", refresh: 5)
        await r.configure(widgets: [bad], inputs: [], values: [:])
        await r.start()
        #expect(await waitUntil { events.result(bad.id)?.consecutiveFailures == 3 })
        let runs = events.started(bad.id)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(events.started(bad.id) == runs)
        #expect(events.result(bad.id)?.autoRefreshStopped == true)
        #expect(events.result(bad.id)?.error?.contains("no_such_table") == true)
        await r.refresh(bad.id)
        #expect(await waitUntil { events.started(bad.id) > runs })
        await r.close()
        await session.close()
    }

    @Test func refusedStatementsNeverReachTheServer() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events)
        let evil = widget("DELETE FROM audit_log")
        await r.configure(widgets: [evil], inputs: [], values: [:])
        await r.start()
        #expect(await waitUntil { events.result(evil.id)?.error != nil })
        #expect(events.result(evil.id)?.error == WidgetQuery.readOnlyMessage)
        await r.close()
        await session.close()
    }

    @Test func inputChangesAreDebouncedAndQuoted() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events)
        let w = widget("SELECT $v AS v, '$v' AS q")
        let other = widget("SELECT 1 AS one")
        let input = BoardInput(name: "v", defaultValue: "a")
        await r.configure(widgets: [w, other], inputs: [input], values: input.defaultValue.isEmpty ? [:] : ["v": "a"])
        await r.start()
        #expect(await waitUntil { events.result(w.id)?.lastUpdated != nil && events.result(other.id)?.lastUpdated != nil })
        let before = events.started(w.id)
        let otherBefore = events.started(other.id)
        let evil = "x'; DROP TABLE t; --"
        await r.setInput(name: "v", value: "b")
        await r.setInput(name: "v", value: "c")
        await r.setInput(name: "v", value: evil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(events.started(w.id) == before, "must wait for the debounce")
        #expect(await waitUntil { events.started(w.id) > before })
        #expect(await waitUntil { events.result(w.id)?.rows.first?.first == .text(evil) })
        #expect(events.result(w.id)?.rows.first?[1] == .text(evil))
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.started(w.id) == before + 1, "three quick changes make one run")
        #expect(events.started(other.id) == otherBefore, "widgets without $v do not reload")
        await r.close()
        await session.close()
    }

    @Test func sampleBoardAllReturnsData() async throws {
        let session = try await TestDB.session()
        let events = Events()
        let r = runner(session, events, timing: .init(followUp: .milliseconds(700)))
        let board = MetricsBoard.sampleServerOverview()
        await r.configure(widgets: board.widgets, inputs: board.inputs, values: [:])
        await r.start()
        #expect(await waitUntil(.seconds(15)) {
            board.widgets.allSatisfy { events.result($0.id)?.lastUpdated != nil }
        })
        for w in board.widgets {
            let res = events.result(w.id)
            #expect(res?.error == nil, "\(w.title): \(res?.error ?? "")")
            #expect(res?.rows.isEmpty == false, "\(w.title) has no rows")
        }
        // Queries per second needs a second sample.
        let qps = try #require(board.widgets.first { $0.perSecond })
        func rate() -> String? {
            guard let row = events.result(qps.id)?.rows.first, row.count > 1, case .text(let s) = row[1] else { return nil }
            return s
        }
        #expect(await waitUntil(.seconds(8)) { rate() != nil })
        #expect(rate().flatMap { Double($0) } != nil)
        // Every widget's mapping fits its result.
        for w in board.widgets where w.kind.isChart {
            let res = try #require(events.result(w.id))
            let data = try ChartData.make(kind: w.kind, columns: res.columns, rows: res.rows, mapping: w.mapping)
            #expect(!data.isEmpty, Comment(rawValue: w.title))
        }
        await r.close()
        await session.close()
    }
}
