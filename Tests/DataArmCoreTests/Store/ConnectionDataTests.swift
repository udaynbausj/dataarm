import Foundation
import Testing
@testable import DataArmCore

@Suite struct ConnectionDataTests {
    /// Everything one connection can leave on disk, written for real into `dir`.
    private func fill(_ id: UUID, in dir: URL, saved: SavedQueries, boards: MetricsBoardStore, secrets: InMemorySecretStore) async throws {
        // Consoles with local history, in the connection's own folder.
        let folder = ConsoleFolder(directory: dir.appendingPathComponent("consoles/\(id.uuidString)", isDirectory: true))
        let pad = try folder.save(Scratchpad(title: "orders.sql", text: "SELECT secret FROM payroll", order: 0))
        ConsoleHistory(folder: folder).snapshot(pad.id, text: "SELECT secret FROM payroll", reason: .manual)
        // Query history.
        let history = QueryHistory(directory: dir.appendingPathComponent("History"), connectionID: id)
        try await history.append(HistoryEntry(sql: "SELECT * FROM payroll", duration: 0.1))
        // Favourites: one for this connection, one for every connection.
        try await saved.add(name: "mine \(id.uuidString.prefix(4))", sql: "SELECT 1 FROM payroll -- \(id.uuidString.prefix(4))", connectionID: id)
        try await saved.add(name: "shared \(id.uuidString.prefix(4))", sql: "SELECT 2 -- \(id.uuidString.prefix(4))", connectionID: nil)
        // Boards: one for this connection, one for every connection.
        try await boards.add(MetricsBoard(name: "mine \(id.uuidString.prefix(4))", connectionID: id))
        try await boards.add(MetricsBoard(name: "shared \(id.uuidString.prefix(4))", connectionID: nil))
        // Diagram layout.
        DiagramStateStore(directory: dir.appendingPathComponent("diagrams")).save(DiagramSavedState(), connection: id, database: "shop")
        // Files older versions wrote.
        for (sub, file) in [("Consoles", "consoles-"), ("Scratchpads", "scratchpads-"), ("Drafts", "drafts-")] {
            let d = dir.appendingPathComponent(sub)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try "[]".write(to: d.appendingPathComponent("\(file)\(id.uuidString).json"), atomically: true, encoding: .utf8)
        }
        try secrets.setPassword("hunter2", for: id)
    }

    private func everything(under dir: URL) -> [URL] {
        let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!
        return walker.compactMap { $0 as? URL }
    }

    private func mentions(_ id: UUID, under dir: URL) -> [String] {
        let needle = id.uuidString.lowercased()
        var hits: [String] = []
        for url in everything(under: dir) {
            if url.path.lowercased().contains(needle) { hits.append("name: " + url.path); continue }
            if let text = try? String(contentsOf: url, encoding: .utf8), text.lowercased().contains(needle) { hits.append("text: " + url.path) }
        }
        return hits
    }

    @Test func removesEverythingOfOneConnectionAndNothingOfTheOther() async throws {
        let dir = tempDir()
        let saved = SavedQueries(directory: dir), boards = MetricsBoardStore(directory: dir.appendingPathComponent("boards"))
        let secrets = InMemorySecretStore()
        let a = UUID(), b = UUID()
        try await fill(a, in: dir, saved: saved, boards: boards, secrets: secrets)
        try await fill(b, in: dir, saved: saved, boards: boards, secrets: secrets)
        #expect(!mentions(a, under: dir).isEmpty)

        let report = await ConnectionData.removeEverything(for: a, in: dir, saved: saved, boards: boards, secrets: secrets)

        #expect(report.isClean, "\(report)")
        #expect(mentions(a, under: dir) == [])
        #expect(try secrets.password(for: a) == nil)
        // The other connection keeps all of it.
        #expect(try secrets.password(for: b) == "hunter2")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("History/history-\(b.uuidString).jsonl").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("consoles/\(b.uuidString)/orders.sql").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("consoles/\(b.uuidString)/.history").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Drafts/drafts-\(b.uuidString).json").path))
        // b's own favourite and board, plus both "every connection" ones, are still there.
        let savedLeft = try await saved.all().count, savedForB = try await saved.queries(for: b).count
        let boardsLeft = try await boards.all().count, boardsForB = try await boards.boards(for: b).count
        #expect(savedLeft == 3 && savedForB == 3)
        #expect(boardsLeft == 3 && boardsForB == 3)
        let diagrams = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("diagrams").path)) ?? []
        #expect(diagrams.count == 1 && diagrams[0].hasPrefix(b.uuidString))
    }

    @Test func sweepFindsAFileNoStoreKnowsAbout() async throws {
        let dir = tempDir()
        let id = UUID()
        try "name only".write(to: dir.appendingPathComponent("notes-\(id.uuidString).txt"), atomically: true, encoding: .utf8)
        try "SELECT * FROM t -- \(id.uuidString.lowercased())".write(to: dir.appendingPathComponent("stray.txt"), atomically: true, encoding: .utf8)
        let report = await ConnectionData.removeEverything(for: id, in: dir, saved: SavedQueries(directory: dir),
                                                           boards: MetricsBoardStore(directory: dir.appendingPathComponent("boards")),
                                                           secrets: InMemorySecretStore())
        // The file named after the id is deleted; the one that only mentions it is reported, not touched.
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes-\(id.uuidString).txt").path))
        #expect(report.leftovers.map(\.lastPathComponent) == ["stray.txt"])
        #expect(!report.isClean)
    }

    @Test func scrubDropsOnlyThisConnectionsSettings() {
        let a = UUID(), b = UUID()
        let values: [String: Any] = [
            "dataarm.tableLayout.\(a.uuidString).shop.orders": "{}",
            "dataarm.tableLayout.\(b.uuidString).shop.orders": "{}",
            "export.last.\(a.uuidString.lowercased())": "x",
            "explorer.count.\(a.uuidString)": "4",
            "sidebar.expanded.\(a.uuidString)": ["db:shop"],
            "main.expandedConnections": [a.uuidString, b.uuidString, "folder-closed:Prod"],
            "consoles.expanded": "root\nconsoles\nconn:\(a.uuidString)\nconn:\(b.uuidString)",
            "appearance": "dark",
        ]
        let out = ConnectionData.scrub(values, id: a)
        #expect(Set(out.keys) == ["dataarm.tableLayout.\(b.uuidString).shop.orders", "main.expandedConnections", "consoles.expanded", "appearance"])
        #expect(out["main.expandedConnections"] as? [String] == [b.uuidString, "folder-closed:Prod"])
        #expect(out["consoles.expanded"] as? String == "root\nconsoles\nconn:\(b.uuidString)")
        #expect(out["appearance"] as? String == "dark")
    }
}
