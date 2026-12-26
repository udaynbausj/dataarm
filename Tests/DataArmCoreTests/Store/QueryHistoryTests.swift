import Foundation
import Testing
@testable import DataArmCore

@Suite struct QueryHistoryTests {
    func make(limit: Int = 5000, slack: Int = 250, dir: URL? = nil, id: UUID = UUID()) -> (QueryHistory, URL) {
        let d = dir ?? tempDir()
        return (QueryHistory(directory: d, connectionID: id, limit: limit, slack: slack), d)
    }

    @Test func appendAndRecentNewestFirst() async throws {
        let (h, _) = make()
        for i in 1...5 { try await h.append(HistoryEntry(sql: "SELECT \(i)", duration: 0.01 * Double(i), rowCount: i, database: "shop")) }
        let r = await h.recent(limit: 3)
        #expect(r.map(\.sql) == ["SELECT 5", "SELECT 4", "SELECT 3"])
        #expect(r[0].rowCount == 5 && r[0].database == "shop" && r[0].failed == false)
        #expect(await h.recent(limit: 100).count == 5)
        #expect(await h.recent(limit: 0).isEmpty)
    }

    @Test func errorsAreKept() async throws {
        let (h, _) = make()
        try await h.append(HistoryEntry(sql: "SELEC 1", duration: 0.001, errorMessage: "You have an error in your SQL syntax"))
        let e = try #require(await h.recent().first)
        #expect(e.failed && e.errorMessage?.contains("syntax") == true && e.rowCount == nil)
    }

    @Test func survivesReopen() async throws {
        let id = UUID()
        let (h, dir) = make(id: id)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        try await h.append(HistoryEntry(sql: "SELECT 'é😀\n'", executedAt: when, duration: 1.5, rowCount: 1))
        let (h2, _) = make(dir: dir, id: id)
        let e = try #require(await h2.recent().first)
        #expect(e.sql == "SELECT 'é😀\n'" && e.executedAt == when && e.duration == 1.5)
    }

    @Test func oneFilePerConnection() async throws {
        let dir = tempDir()
        let (a, _) = make(dir: dir)
        let (b, _) = make(dir: dir)
        try await a.append(HistoryEntry(sql: "A", duration: 0))
        try await b.append(HistoryEntry(sql: "B", duration: 0))
        #expect(await a.recent().map(\.sql) == ["A"])
        #expect(await b.recent().map(\.sql) == ["B"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jsonl") }.count == 2)
    }

    @Test func fileIsJSONLines() async throws {
        let (h, _) = make()
        try await h.append(HistoryEntry(sql: "SELECT 1", duration: 0))
        try await h.append(HistoryEntry(sql: "SELECT 2\nFROM t", duration: 0))
        let text = try String(contentsOf: h.fileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)   // the newline inside the SQL is escaped, not a line break
        for l in lines { #expect((try? JSONSerialization.jsonObject(with: Data(l.utf8))) != nil) }
    }

    @Test func capKeepsNewestEntries() async throws {
        let (h, _) = make(limit: 10, slack: 5)
        for i in 1...40 { try await h.append(HistoryEntry(sql: "q\(i)", duration: 0)) }
        let all = await h.recent(limit: 1000)
        #expect(all.count == 10)
        #expect(all.first?.sql == "q40" && all.last?.sql == "q31")
        // The file itself stays small too: never more than limit + slack lines.
        let lines = try String(contentsOf: h.fileURL, encoding: .utf8).split(separator: "\n").count
        #expect(lines <= 15)
    }

    @Test func capAppliesWhenReopeningABigFile() async throws {
        let id = UUID()
        let (big, dir) = make(limit: 1000, slack: 1000, id: id)
        for i in 1...30 { try await big.append(HistoryEntry(sql: "q\(i)", duration: 0)) }
        let (small, _) = make(limit: 10, slack: 0, dir: dir, id: id)
        #expect(await small.recent(limit: 100).count == 10)
        try await small.append(HistoryEntry(sql: "q31", duration: 0))
        let lines = try String(contentsOf: small.fileURL, encoding: .utf8).split(separator: "\n").count
        #expect(lines == 10)
        #expect(await small.recent(limit: 1).first?.sql == "q31")
    }

    @Test func defaultCapIs5000() {
        #expect(QueryHistory.defaultLimit == 5000)
    }

    @Test func searchIsCaseInsensitiveNewestFirst() async throws {
        let (h, _) = make()
        for s in ["SELECT * FROM Orders", "select 1", "UPDATE orders SET a = 1", "SHOW TABLES"] {
            try await h.append(HistoryEntry(sql: s, duration: 0))
        }
        #expect(await h.search("orders").map(\.sql) == ["UPDATE orders SET a = 1", "SELECT * FROM Orders"])
        #expect(await h.search("ORDERS", limit: 1).count == 1)
        #expect(await h.search("nothing").isEmpty)
        #expect(await h.search("  ").count == 4)
    }

    @Test func damagedLinesAreSkipped() async throws {
        let (h, _) = make()
        try await h.append(HistoryEntry(sql: "ok1", duration: 0))
        let handle = try FileHandle(forWritingTo: h.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{not json\n\n{\"half\":".utf8))
        try handle.close()
        try await h.append(HistoryEntry(sql: "ok2", duration: 0))
        let r = await h.recent()
        #expect(r.map(\.sql).contains("ok1") && r.map(\.sql).contains("ok2"))
    }

    @Test func hugeStatementsAreCut() async throws {
        let (h, _) = make()
        try await h.append(HistoryEntry(sql: String(repeating: "x", count: 500_000), duration: 0))
        let e = try #require(await h.recent().first)
        #expect(e.sql.count == QueryHistory.maxSQLLength + 1)
    }

    @Test func clear() async throws {
        let (h, _) = make()
        try await h.append(HistoryEntry(sql: "a", duration: 0))
        try await h.clear()
        #expect(await h.recent().isEmpty)
        try await h.append(HistoryEntry(sql: "b", duration: 0))
        #expect(await h.recent().map(\.sql) == ["b"])
    }

    @Test func emptyHistory() async {
        let (h, _) = make()
        #expect(await h.recent().isEmpty)
        #expect(await h.search("x").isEmpty)
    }

    @Test func concurrentAppendsAreAllKept() async throws {
        let (h, _) = make()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<100 { g.addTask { try await h.append(HistoryEntry(sql: "q\(i)", duration: 0)) } }
            try await g.waitForAll()
        }
        #expect(await h.recent(limit: 1000).count == 100)
    }

    @Test func timingsAreKeptAndOldEntriesStillLoad() async throws {
        let (h, dir) = make()
        try await h.append(HistoryEntry(sql: "SELECT 1", duration: 0.05, rowCount: 1, executionTime: 0.04, fetchTime: 0.01))
        // A line written before the timings existed.
        let old = #"{"id":"6A0F1C2E-7B5D-4C3A-9E1F-2B3C4D5E6F70","sql":"SELECT 2","executedAt":"2026-11-01T10:00:00Z","duration":0.2}"#
        let handle = try FileHandle(forUpdating: h.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((old + "\n").utf8))
        try handle.close()
        let (again, _) = make(dir: dir, id: UUID(uuidString: h.fileURL.lastPathComponent.dropFirst(8).prefix(36).description)!)
        let all = await again.recent(limit: 10)
        #expect(all.count == 2)
        let new = all.first { $0.sql == "SELECT 1" }
        #expect(new?.executionTime == 0.04 && new?.fetchTime == 0.01)
        let legacy = all.first { $0.sql == "SELECT 2" }
        #expect(legacy != nil && legacy?.executionTime == nil && legacy?.fetchTime == nil)
    }
}
