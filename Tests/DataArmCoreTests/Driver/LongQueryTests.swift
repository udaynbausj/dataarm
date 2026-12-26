import Foundation
import Testing
@testable import DataArmCore

/// Counts rows from a stream callback. The callbacks are @Sendable, so state goes through a lock.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows = 0
    private var _batches = 0
    private var _columns: [ResultColumn] = []
    private var _peakFootprint: UInt64 = 0

    func add(_ rows: [Row]) {
        let footprint = physicalFootprint()
        lock.withLock {
            _rows += rows.count
            _batches += 1
            _peakFootprint = max(_peakFootprint, footprint)
        }
    }
    func setColumns(_ c: [ResultColumn]) { lock.withLock { _columns = c } }
    var rows: Int { lock.withLock { _rows } }
    var batches: Int { lock.withLock { _batches } }
    var columns: [ResultColumn] { lock.withLock { _columns } }
    var peakFootprint: UInt64 { lock.withLock { _peakFootprint } }
}

private struct DiskFull: Error {}

/// Row limits, streaming, cancel, and lost connections. Serialized because the memory check and
/// the timing checks are easier to trust when these do not compete with each other.
@Suite(.enabled(if: TestDB.available), .serialized)
struct LongQueryTests {
    @Test func rowLimitStopsEarlyAndLeavesTheConnectionUsable() async throws {
        try await TestDB.withTab { _, tab in
            let start = ContinuousClock.now
            let r = try await tab.run("SELECT * FROM orders", rowLimit: 1_000)
            let elapsed = ContinuousClock.now - start
            #expect(r.rows.count == 1_000)
            #expect(r.hitRowLimit)
            #expect(r.rows.first?.first == .text("1"))
            #expect(elapsed < .seconds(1), "took \(elapsed)")
            let count = try await tab.run("SELECT COUNT(*) FROM orders")
            #expect(count.rows == [[.text("300000")]])
        }
    }

    @Test func rowLimitOnALargeSortedResult() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT o.*, c.email FROM orders o JOIN customers c ON c.id = o.customer_id",
                                      rowLimit: 50_000)
            #expect(r.rows.count == 50_000 && r.hitRowLimit)
            let got1 = try await tab.run("SELECT 1")
            #expect(got1.rows == [[.text("1")]])
        }
    }

    @Test func rowLimitIsExact() async throws {
        try await TestDB.withTab { _, tab in
            let all = try await tab.run("SELECT id FROM products", rowLimit: 200)
            #expect(all.rows.count == 200 && !all.hitRowLimit)
            let cut = try await tab.run("SELECT id FROM products", rowLimit: 199)
            #expect(cut.rows.count == 199 && cut.hitRowLimit)
            let none = try await tab.run("SELECT id FROM products", rowLimit: 0)
            #expect(none.rows.isEmpty && none.hitRowLimit && none.columns.count == 1)
        }
    }

    @Test func streamsAllOrdersWithFlatMemory() async throws {
        try await TestDB.withTab { _, tab in
            let counter = Counter()
            let before = physicalFootprint()
            let (rows, duration, _, _, _) = try await tab.stream("SELECT * FROM orders",
                onColumns: { counter.setColumns($0) },
                onRows: { batch in
                    counter.add(batch)
                    // A slow reader, so back-pressure has to kick in.
                    try await Task.sleep(for: .milliseconds(2))
                })
            #expect(rows == 300_000)
            #expect(counter.rows == 300_000)
            #expect(counter.batches >= 300)
            #expect(counter.columns.map(\.name) == ["id", "customer_id", "product_id", "quantity", "status", "note", "placed_at"])
            #expect(duration > .zero)
            let pipe = try #require(await tab.lastPipe)
            let maxPending = await pipe.readMaxPending()
            #expect(maxPending <= pipe.highWater + 1, "reader fell \(maxPending) batches behind")
            // Keeping all 300k rows costs ~80 MB; streaming should stay far below that.
            let growth = Int64(counter.peakFootprint) - Int64(before)
            #expect(growth < 40 * 1024 * 1024, "memory grew by \(growth / 1024 / 1024) MB")
            let got2 = try await tab.run("SELECT 1")
            #expect(got2.rows == [[.text("1")]])
        }
    }

    @Test func streamStopsWhenTheReaderFails() async throws {
        try await TestDB.withTab { _, tab in
            let counter = Counter()
            let start = ContinuousClock.now
            do {
                _ = try await tab.stream("SELECT * FROM orders", onColumns: { _ in }, onRows: { batch in
                    counter.add(batch)
                    if counter.batches == 3 { throw DiskFull() }
                })
                Issue.record("Expected the reader's error")
            } catch is DiskFull {
            }
            #expect(counter.batches == 3)
            #expect(ContinuousClock.now - start < .seconds(2))
            let got3 = try await tab.run("SELECT COUNT(*) FROM products")
            #expect(got3.rows == [[.text("200")]])
        }
    }

    @Test func streamReportsServerErrors() async throws {
        try await TestDB.withTab { _, tab in
            await expectDataArmError({
                try await tab.stream("SELECT * FROM nope", onColumns: { _ in }, onRows: { _ in })
            }) {
                if case .server(1146, _, _) = $0 { return true }
                return false
            }
            let got4 = try await tab.run("SELECT 1")
            #expect(got4.rows == [[.text("1")]])
        }
    }

    @Test func cancelStopsSleepQuickly() async throws {
        try await TestDB.withTab { _, tab in
            let task = Task { try await tab.run("SELECT SLEEP(30)") }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            await tab.cancel()
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            #expect(ContinuousClock.now - start < .seconds(1))
            let got5 = try await tab.run("SELECT 'next'")
            #expect(got5.rows == [[.text("next")]])
        }
    }

    @Test func cancelStopsAHeavyQuery() async throws {
        try await TestDB.withTab { _, tab in
            let task = Task {
                try await tab.run("SELECT COUNT(*) FROM orders a JOIN orders b ON a.id < b.id WHERE b.id < 200000")
            }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            await tab.cancel()
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            #expect(ContinuousClock.now - start < .seconds(1))
            let got6 = try await tab.run("SELECT 'next'")
            #expect(got6.rows == [[.text("next")]])
        }
    }

    @Test func taskCancellationCancelsTheQuery() async throws {
        try await TestDB.withTab { _, tab in
            let task = Task { try await tab.run("SELECT SLEEP(30)") }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            task.cancel()
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            #expect(ContinuousClock.now - start < .seconds(1))
            let got7 = try await tab.run("SELECT 'next'")
            #expect(got7.rows == [[.text("next")]])
        }
    }

    @Test func cancelBeforeStartThrowsCancelled() async throws {
        try await TestDB.withTab { _, tab in
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await tab.run("SELECT 1")
            }
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            let got8 = try await tab.run("SELECT 'next'")
            #expect(got8.rows == [[.text("next")]])
        }
    }

    @Test func cancelStopsAStream() async throws {
        try await TestDB.withTab { _, tab in
            let counter = Counter()
            let task = Task {
                try await tab.stream("SELECT * FROM orders", onColumns: { _ in }, onRows: { batch in
                    counter.add(batch)
                    try? await Task.sleep(for: .milliseconds(20))
                })
            }
            try await Task.sleep(for: .milliseconds(200))
            await tab.cancel()
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            #expect(counter.rows < 300_000)
            let got9 = try await tab.run("SELECT 'next'")
            #expect(got9.rows == [[.text("next")]])
        }
    }

    @Test func taskCancellationStopsAStream() async throws {
        try await TestDB.withTab { _, tab in
            let counter = Counter()
            let task = Task {
                try await tab.stream("SELECT * FROM orders", onColumns: { _ in }, onRows: { batch in
                    counter.add(batch)
                    try? await Task.sleep(for: .milliseconds(20))
                })
            }
            try await Task.sleep(for: .milliseconds(200))
            let start = ContinuousClock.now
            task.cancel()
            await expectDataArmError({ try await task.value }) { $0 == .cancelled }
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(counter.rows < 300_000)
            let next = try await tab.run("SELECT 'next'")
            #expect(next.rows == [[.text("next")]])
        }
    }

    @Test func cancelWhenIdleDoesNothing() async throws {
        try await TestDB.withTab { _, tab in
            await tab.cancel()
            let got10 = try await tab.run("SELECT 1")
            #expect(got10.rows == [[.text("1")]])
        }
    }

    @Test func twoTabsRunAtTheSameTime() async throws {
        try await TestDB.withTab { session, tab in
            let other = try await session.makeQueryConnection()
            #expect(await tab.connectionID != other.connectionID)
            let start = ContinuousClock.now
            async let slow = tab.run("SELECT SLEEP(1)")
            try await Task.sleep(for: .milliseconds(100))
            let fastStart = ContinuousClock.now
            let fast = try await other.run("SELECT COUNT(*) FROM products")
            #expect(ContinuousClock.now - fastStart < .milliseconds(500))
            #expect(fast.rows == [[.text("200")]])
            _ = try await slow
            #expect(ContinuousClock.now - start < .milliseconds(1_800))
            // Schema reads use the control connection, so they do not wait for a tab either.
            async let slow2 = tab.run("SELECT SLEEP(1)")
            try await Task.sleep(for: .milliseconds(100))
            let schemaStart = ContinuousClock.now
            _ = try await session.schema.databases()
            #expect(ContinuousClock.now - schemaStart < .milliseconds(500))
            _ = try await slow2
        }
    }

    @Test func connectionKilledWhileIdleReconnectsQuietly() async throws {
        try await TestDB.withTab { session, tab in
            try await tab.use(database: "dataarm_empty")
            let killer = try await session.makeQueryConnection()
            let oldID = await tab.connectionID
            _ = try await killer.run("KILL \(oldID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            let r = try await tab.run("SELECT DATABASE()")
            #expect(r.rows == [[.text("dataarm_empty")]]) // same database after the reconnect
            #expect(await tab.connectionID != oldID)
        }
    }

    @Test func connectionKilledMidQueryIsConnectionLost() async throws {
        try await TestDB.withTab { session, tab in
            let killer = try await session.makeQueryConnection()
            let id = await tab.connectionID
            let task = Task { try await tab.run("SELECT SLEEP(10)") }
            try await Task.sleep(for: .milliseconds(300))
            _ = try await killer.run("KILL \(id)", askedBy: .person)
            await expectDataArmError({ try await task.value }) {
                if case .connectionLost = $0 { return true }
                return false
            }
            let got11 = try await tab.run("SELECT 1")
            #expect(got11.rows == [[.text("1")]])
        }
    }

    @Test func connectionLostInsideATransactionIsReported() async throws {
        try await TestDB.withTab { session, tab in
            let killer = try await session.makeQueryConnection()
            _ = try await tab.run("START TRANSACTION", askedBy: .person)
            _ = try await tab.run("SELECT * FROM products LIMIT 1")
            let victim = await tab.connectionID
            _ = try await killer.run("KILL \(victim)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            await expectDataArmError({ try await tab.run("COMMIT", askedBy: .person) }) {
                if case .connectionLost(let message) = $0 { return message.contains("transaction") }
                return false
            }
            let got12 = try await tab.run("SELECT 1")
            #expect(got12.rows == [[.text("1")]])
        }
    }

    @Test func controlConnectionIsKeptAliveAndReopened() async throws {
        let session = try await TestDB.session(keepAlive: .milliseconds(300))
        let tab = try await session.makeQueryConnection()
        let oldID = try #require(await session.controlConnectionID)
        _ = try await tab.run("KILL \(oldID)", askedBy: .person)
        // The keep-alive notices the dead connection and opens a new one without being asked.
        let deadline = ContinuousClock.now + .seconds(5)
        var newID = await session.controlConnectionID
        while (newID == nil || newID == oldID) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            newID = await session.controlConnectionID
        }
        #expect(newID != nil && newID != oldID)
        let got13 = try await session.schema.databases()
        #expect(got13.contains("dataarm_shop"))
        await session.close()
    }

    @Test func schemaReadAfterControlDiesReconnectsQuietly() async throws {
        try await TestDB.withTab { session, tab in
            let oldID = try #require(await session.controlConnectionID)
            _ = try await tab.run("KILL \(oldID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            let got14 = try await session.schema.databases()
            #expect(got14.contains("dataarm_shop"))
            #expect(await session.controlConnectionID != oldID)
        }
    }

    /// Values over 16 MB arrive split over several packets.
    @Test(arguments: [17_000_000, 34_000_000])
    func valuesBiggerThanOnePacket(size: Int) async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT REPEAT('a', \(size)) AS big, 'after' AS small, x'00' AS b")
            let row = try #require(r.rows.first)
            if case .text(let big) = row[0] {
                #expect(big.utf8.count == size && big.utf8.allSatisfy { $0 == 0x61 })
            } else {
                Issue.record("Expected text")
            }
            #expect(row[1] == .text("after") && row[2] == .bytes(Data([0])))
            let next = try await tab.run("SELECT 1")
            #expect(next.rows == [[.text("1")]])
        }
    }

    @Test func pingsBeforeAQueryAfterBeingIdle() async throws {
        try await TestDB.withTab { session, tab in
            await tab.setIdlePingAfter(.zero)
            let first = try await tab.run("SELECT 1")
            #expect(first.rows == [[.text("1")]])
            let killer = try await session.makeQueryConnection()
            let oldID = await tab.connectionID
            _ = try await killer.run("KILL \(oldID)", askedBy: .person)
            try await Task.sleep(for: .milliseconds(200))
            let second = try await tab.run("SELECT 2")
            #expect(second.rows == [[.text("2")]])
            #expect(await tab.connectionID != oldID)
        }
    }

    @Test func closingTheSessionClosesItsTabs() async throws {
        let session = try await TestDB.session()
        let tab = try await session.makeQueryConnection()
        await session.close()
        await expectDataArmError({ try await tab.run("SELECT 1") }) {
            if case .invalid = $0 { return true }
            return false
        }
    }
}
