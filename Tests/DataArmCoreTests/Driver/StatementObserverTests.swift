import Foundation
import Testing
@testable import DataArmCore

/// Collects events until `count` finished ones have arrived.
private func collect(_ stream: AsyncStream<StatementEvent>, finished count: Int) -> Task<[StatementEvent], Never> {
    Task {
        var out: [StatementEvent] = []
        var done = 0
        for await e in stream {
            out.append(e)
            if case .finished = e { done += 1; if done == count { break } }
        }
        return out
    }
}

private func started(_ events: [StatementEvent]) -> [StatementEvent.Started] {
    events.compactMap { if case .started(let s) = $0 { s } else { nil } }
}
private func finished(_ events: [StatementEvent]) -> [StatementEvent.Finished] {
    events.compactMap { if case .finished(let f) = $0 { f } else { nil } }
}

@Suite(.enabled(if: TestDB.available))
struct StatementObserverTests {
    @Test func runReportsStartAndFinish() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 1)
        let tab = try await session.makeQueryConnection(label: "orders", kind: .table)
        _ = try await tab.run("SELECT * FROM dataarm_shop.customers LIMIT 7")
        let events = await task.value
        let s = try #require(started(events).first), f = try #require(finished(events).first)
        #expect(s.label == "orders" && s.kind == .table && !s.isInternal && s.sql.contains("customers"))
        #expect(s.id == f.id && f.outcome == .rows(7))
        #expect(f.executionTime != nil && f.fetchTime != nil && (f.bytes ?? 0) > 0)
        await session.close()
    }

    @Test func errorCarriesCode() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 1)
        let tab = try await session.makeQueryConnection()
        _ = try? await tab.run("SELECT nope FROM dataarm_shop.customers")
        let f = try #require(finished(await task.value).first)
        guard case .error(let code, let message) = f.outcome else { Issue.record("not an error: \(f.outcome)"); return }
        #expect(code == 1054 && message.contains("nope"))
        await session.close()
    }

    @Test func cancelReportsCancelled() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 2) // the run and its KILL QUERY
        let tab = try await session.makeQueryConnection()
        let run = Task { try await tab.run("SELECT SLEEP(5)") }
        try await Task.sleep(for: .milliseconds(300))
        await tab.cancel()
        _ = try? await run.value
        let events = await task.value
        #expect(finished(events).contains { $0.outcome == .cancelled })
        #expect(started(events).contains { $0.sql.hasPrefix("KILL") && $0.isInternal })
        await session.close()
    }

    @Test func streamReportsRows() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 1)
        let tab = try await session.makeQueryConnection(label: "export", kind: .export)
        let out = try await tab.stream("SELECT * FROM dataarm_shop.products", onColumns: { _ in }, onRows: { _ in })
        let f = try #require(finished(await task.value).first)
        #expect(f.outcome == .rows(Int(out.rows)) && out.rows == 200)
        await session.close()
    }

    @Test func internalStatementsAreFlagged() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 4)
        let tab = try await session.makeQueryConnection()
        _ = try await tab.run("SET autocommit = 1", askedBy: .person)
        _ = try await tab.run("SELECT 1")
        _ = try await tab.run("SHOW WARNINGS")
        _ = try await session.schema.databases()
        let s = started(await task.value)
        #expect(s.map(\.isInternal) == [true, false, true, true])
        #expect(s.last?.kind == .schema && s.last?.label == "schema")
        await session.close()
    }

    @Test func checkerConnectionIsInternal() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 1)
        let tab = try await session.makeQueryConnection()
        _ = ServerSyntaxChecker(connection: tab)
        _ = try await tab.run("SELECT 1")
        let s = try #require(started(await task.value).first)
        #expect(s.kind == .check && s.isInternal)
        await session.close()
    }

    @Test func twoConnectionsInterleave() async throws {
        let session = try await TestDB.session()
        let task = collect(session.statementEvents, finished: 2)
        let a = try await session.makeQueryConnection(label: "a")
        let b = try await session.makeQueryConnection(label: "b")
        async let slow = a.run("SELECT SLEEP(0.4)")
        try await Task.sleep(for: .milliseconds(100))
        _ = try await b.run("SELECT 2")
        _ = try await slow
        let events = await task.value
        let order = events.map { e -> String in
            switch e { case .started(let s): "s-\(s.label)"; case .finished: "f" }
        }
        #expect(order == ["s-a", "s-b", "f", "f"])
        let fin = finished(events)
        #expect(fin[0].id == started(events)[1].id && fin[1].id == started(events)[0].id)
        await session.close()
    }

    @Test func secretsAreRedactedAndTextIsCapped() {
        let text = StatementObserver.clean("CREATE USER 'a'@'%' IDENTIFIED BY 'hunter2'")
        #expect(!text.contains("hunter2") && text.contains("***"))
        #expect(!StatementObserver.clean("SELECT PASSWORD('abc')").contains("abc"))
        #expect(StatementObserver.clean(String(repeating: "x", count: 150_000)).count == 100_001)
    }

    @Test func noListenersNoWork() {
        let o = StatementObserver()
        var built = false
        o.emit { built = true; return .finished(.init(id: UUID(), outcome: .cancelled, duration: .zero, hitRowLimit: false)) }
        #expect(!built && !o.hasListeners)
    }
}
