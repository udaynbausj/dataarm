import Foundation
import Testing
@testable import DataArmCore

/// Execution vs fetch time, bytes received, and SHOW WARNINGS. Serialized so timings are not
/// skewed by other heavy tests in this suite.
@Suite(.enabled(if: TestDB.available), .serialized)
struct TimingTests {
    private func parts(_ r: StatementResult) throws -> (Duration, Duration, UInt64) {
        (try #require(r.executionTime), try #require(r.fetchTime), try #require(r.bytesReceived))
    }

    /// Execution plus fetch is the total, give or take the hops between threads. On an idle machine
    /// the gap is well under a millisecond; with the whole suite running in parallel a hop can take
    /// tens of milliseconds, so the bound is loose.
    private func expectAddsUp(_ r: StatementResult, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let (exec, fetch, _) = try parts(r)
        let gap = r.duration - (exec + fetch)
        let allowed = max(.milliseconds(50), r.duration / 10)
        #expect(gap >= .zero && gap < allowed, "duration \(r.duration), exec \(exec), fetch \(fetch)",
                sourceLocation: sourceLocation)
    }

    @Test func sleepIsExecutionNotFetch() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT SLEEP(0.3)")
            let (exec, fetch, bytes) = try parts(r)
            #expect(exec >= .milliseconds(280), "execution \(exec)")
            #expect(fetch < .milliseconds(20), "fetch \(fetch)")
            #expect(bytes > 0 && bytes < 1_000)
            try expectAddsUp(r)
        }
    }

    @Test func manyRowsTakeFetchTime() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM orders LIMIT 100000")
            #expect(r.rows.count == 100_000 && !r.hitRowLimit)
            let (_, fetch, bytes) = try parts(r)
            #expect(fetch > .milliseconds(5), "fetch \(fetch)")
            // ~60 bytes a row on the wire.
            #expect(bytes > 1_000_000 && bytes < 20_000_000, "bytes \(bytes)")
            try expectAddsUp(r)
        }
    }

    @Test func writeHasNoFetchTime() async throws {
        try await TestDB.withScratchDatabase { _, tab, _ in
            _ = try await tab.run("CREATE TABLE t (id INT PRIMARY KEY, v INT)", askedBy: .person)
            _ = try await tab.run("INSERT INTO t VALUES (1, 1), (2, 2)", askedBy: .person)
            let r = try await tab.run("UPDATE t SET v = v + 1", askedBy: .person)
            #expect(r.affectedRows == 2)
            let (_, fetch, bytes) = try parts(r)
            #expect(fetch < .milliseconds(1), "fetch \(fetch)")
            #expect(bytes > 0 && bytes < 200)
            try expectAddsUp(r)
        }
    }

    @Test func rowLimitStopsTheFetchClock() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM orders", rowLimit: 1_000)
            #expect(r.hitRowLimit)
            let (exec, fetch, bytes) = try parts(r)
            #expect(exec + fetch <= r.duration) // duration also has the drain and the KILL
            #expect(bytes < 1_000_000, "bytes \(bytes)") // only about the 1,000 kept rows
        }
    }

    @Test func streamReportsTheSameNumbers() async throws {
        try await TestDB.withTab { _, tab in
            let outcome = try await tab.stream("SELECT * FROM orders LIMIT 50000", onColumns: { _ in }, onRows: { _ in })
            #expect(outcome.rows == 50_000)
            #expect(outcome.bytesReceived > 500_000)
            #expect(outcome.fetchTime > .zero)
            // Fetch ends at the last packet off the wire. The reader may still be working through
            // the last few batches after that, so duration can be a little longer than the sum.
            #expect(outcome.executionTime + outcome.fetchTime <= outcome.duration)
        }
    }

    @Test func warningsComeFromShowWarnings() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT CAST('abc' AS SIGNED)")
            #expect(r.warningCount == 1)
            let warnings = try await tab.warnings()
            #expect(warnings.count == 1)
            let w = try #require(warnings.first)
            #expect(w.level == .warning && w.code == 1292)
            #expect(w.message.contains("Truncated incorrect INTEGER value"))

            _ = try await tab.run("SELECT 1")
            let none = try await tab.warnings()
            #expect(none.isEmpty)
        }
    }
}
