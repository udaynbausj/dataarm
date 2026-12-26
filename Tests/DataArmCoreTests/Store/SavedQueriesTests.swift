import Foundation
import Testing
@testable import DataArmCore

@Suite struct SavedQueriesTests {
    // Whole seconds: the file stores dates as ISO 8601.
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    func later(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    @Test func startsEmptyAndCreatesFolder() async throws {
        let dir = tempDir().appendingPathComponent("a/b")
        let store = SavedQueries(directory: dir)
        let r = try await store.load()
        #expect(r.queries.isEmpty && r.corruptFileMovedTo == nil)
        try await store.add(name: "x", sql: "SELECT 1")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("saved-queries.json").path))
    }

    @Test func survivesReload() async throws {
        let dir = tempDir()
        let conn = UUID()
        let q = SavedQuery(name: "Big orders", sql: "SELECT * FROM orders", folder: "Reports", connectionID: conn,
                           database: "dataarm_shop", createdAt: t0, updatedAt: later(5), lastUsedAt: later(9), useCount: 3)
        try await SavedQueries(directory: dir).add(q)
        let again = SavedQueries(directory: dir)
        let r = try await again.load()
        #expect(r.queries == [q])
    }

    @Test func queriesForConnectionIncludesGlobal() async throws {
        let store = SavedQueries(directory: tempDir())
        let a = UUID(), b = UUID()
        try await store.add(name: "mine", sql: "SELECT 1", connectionID: a)
        try await store.add(name: "other", sql: "SELECT 2", connectionID: b)
        try await store.add(name: "global", sql: "SELECT 3")
        let names = try await store.queries(for: a).map(\.name)
        #expect(names == ["mine", "global"])
    }

    @Test func updateKeepsUsageAndDates() async throws {
        let store = SavedQueries(directory: tempDir())
        var q = try await store.add(name: "q", sql: "SELECT 1", now: t0)
        try await store.markUsed(id: q.id, now: later(10))
        q.sql = "SELECT 2"
        q.name = "two"
        q.folder = "  F  "
        try await store.update(q, now: later(20))
        let got = try #require(await store.query(id: q.id))
        #expect(got.sql == "SELECT 2" && got.name == "two" && got.folder == "F")
        #expect(got.createdAt == t0 && got.updatedAt == later(20))
        #expect(got.useCount == 1 && got.lastUsedAt == later(10))
    }

    @Test func updateMissingThrows() async throws {
        let store = SavedQueries(directory: tempDir())
        await expectDataArmError({ try await store.update(SavedQuery(name: "n", sql: "s")) }) { if case .invalid = $0 { true } else { false } }
    }

    @Test func renameTrimsAndRejectsEmpty() async throws {
        let store = SavedQueries(directory: tempDir())
        let q = try await store.add(name: "a", sql: "SELECT 1")
        try await store.rename(id: q.id, to: "  b  ")
        #expect(try await store.all().first?.name == "b")
        await expectDataArmError({ try await store.rename(id: q.id, to: "   ") }) { if case .invalid = $0 { true } else { false } }
    }

    @Test func deleteRemoves() async throws {
        let dir = tempDir()
        let store = SavedQueries(directory: dir)
        let q = try await store.add(name: "a", sql: "SELECT 1")
        try await store.delete(id: q.id)
        #expect(try await SavedQueries(directory: dir).all().isEmpty)
    }

    @Test func duplicateInsertsAfterOriginalWithFreshCounters() async throws {
        let store = SavedQueries(directory: tempDir())
        let a = try await store.add(name: "a", sql: "SELECT 1", now: t0)
        try await store.add(name: "z", sql: "SELECT 2")
        try await store.markUsed(id: a.id, now: later(1))
        let c1 = try await store.duplicate(id: a.id, now: later(50))
        let c2 = try await store.duplicate(id: a.id, now: later(60))
        #expect(c1.name == "a copy" && c2.name == "a copy 2")
        #expect(c1.id != a.id && c1.useCount == 0 && c1.lastUsedAt == nil && c1.createdAt == later(50))
        #expect(try await store.all().map(\.name) == ["a", "a copy 2", "a copy", "z"])
    }

    @Test func moveToFolderAndFolderList() async throws {
        let store = SavedQueries(directory: tempDir())
        let a = try await store.add(name: "a", sql: "SELECT 1", folder: "beta")
        let b = try await store.add(name: "b", sql: "SELECT 2", folder: "Alpha")
        try await store.add(name: "c", sql: "SELECT 3")
        #expect(try await store.folders() == ["Alpha", "beta"])
        try await store.move(id: a.id, toFolder: "Alpha")
        try await store.move(id: b.id, toFolder: nil)
        #expect(try await store.folders() == ["Alpha"])
        #expect(try await store.all().map(\.folder) == ["Alpha", nil, nil])
        try await store.move(id: a.id, toFolder: "  ")
        #expect(try await store.folders().isEmpty)
    }

    @Test func markUsedCounts() async throws {
        let store = SavedQueries(directory: tempDir())
        let q = try await store.add(name: "a", sql: "SELECT 1", now: t0)
        try await store.markUsed(id: q.id, now: later(3))
        try await store.markUsed(id: q.id, now: later(7))
        let got = try #require(await store.query(id: q.id))
        #expect(got.useCount == 2 && got.lastUsedAt == later(7) && got.updatedAt == t0)
    }

    @Test func searchRanksNameFirstAndIgnoresCase() async throws {
        let store = SavedQueries(directory: tempDir())
        try await store.add(name: "daily", sql: "SELECT * FROM Orders", now: t0)
        try await store.add(name: "Orders by day", sql: "SELECT 1", now: later(1))
        try await store.add(name: "users", sql: "SELECT 2", now: later(2))
        let hits = try await store.search("orders").map(\.name)
        #expect(hits == ["Orders by day", "daily"])
        #expect(try await store.search("  ").count == 3)
        #expect(try await store.search("nothing-like-this").isEmpty)
    }

    @Test func isSavedIgnoresWhitespaceCommentsAndSemicolon() async throws {
        let store = SavedQueries(directory: tempDir())
        let conn = UUID()
        try await store.add(name: "a", sql: "SELECT  *\n  FROM orders;", connectionID: conn)
        #expect(try await store.isSaved(sql: "select * from orders", connectionID: conn) == false)
        #expect(try await store.isSaved(sql: "SELECT * FROM orders /* hi */", connectionID: conn))
        #expect(try await store.isSaved(sql: "  SELECT * FROM orders ;  ", connectionID: conn))
        #expect(try await store.isSaved(sql: "SELECT * FROM orders", connectionID: UUID()) == false)
        #expect(try await store.isSaved(sql: "SELECT 'a  b'", connectionID: conn) == false)
        #expect(try await store.isSaved(sql: "   ", connectionID: conn) == false)
    }

    @Test func isSavedDistinguishesSpacesInsideStrings() async throws {
        let store = SavedQueries(directory: tempDir())
        try await store.add(name: "a", sql: "SELECT 'a  b'")
        #expect(try await store.isSaved(sql: "SELECT 'a b'", connectionID: nil) == false)
        #expect(try await store.isSaved(sql: "SELECT   'a  b'", connectionID: nil))
    }

    @Test func globalQuerySavedCountsOnEveryConnection() async throws {
        let store = SavedQueries(directory: tempDir())
        try await store.add(name: "a", sql: "SELECT 1")
        #expect(try await store.isSaved(sql: "SELECT 1", connectionID: UUID()))
    }

    @Test func toggleAddsWithAutoNameThenRemoves() async throws {
        let store = SavedQueries(directory: tempDir())
        let conn = UUID()
        let on = try await store.toggle(sql: "SELECT id, total FROM orders WHERE total > 5", connectionID: conn, database: "dataarm_shop")
        #expect(on)
        let q = try #require(try await store.all().first)
        #expect(q.name == "SELECT orders …" && q.connectionID == conn && q.database == "dataarm_shop")
        // Keyword case is part of the text, so a lower-case copy is a different statement.
        #expect(try await store.isSaved(sql: "select id, total from orders where total > 5", connectionID: conn) == false)
        let off = try await store.toggle(sql: "SELECT id,total FROM orders WHERE total>5", connectionID: conn)
        #expect(off == false)
        #expect(try await store.all().isEmpty)
    }

    @Test func toggleOffRemoves() async throws {
        let store = SavedQueries(directory: tempDir())
        #expect(try await store.toggle(sql: "SELECT 1", connectionID: nil))
        #expect(try await store.toggle(sql: "SELECT  1 ;", connectionID: nil) == false)
        #expect(try await store.all().isEmpty)
    }

    @Test func toggleEmptyThrows() async throws {
        let store = SavedQueries(directory: tempDir())
        await expectDataArmError({ try await store.toggle(sql: " -- nothing \n", connectionID: nil) }) { if case .invalid = $0 { true } else { false } }
    }

    @Test func autoNames() {
        #expect(SavedQueries.autoName(for: "SELECT * FROM orders") == "SELECT orders")
        #expect(SavedQueries.autoName(for: "select a from `my db`.`orders` o where 1") == "SELECT my db.orders …")
        #expect(SavedQueries.autoName(for: "-- note\nUPDATE customers SET x = 1") == "UPDATE customers …")
        #expect(SavedQueries.autoName(for: "INSERT INTO t (a) VALUES (1)") == "INSERT t …")
        #expect(SavedQueries.autoName(for: "SHOW TABLES") == "SHOW TABLES")
        #expect(SavedQueries.autoName(for: "SELECT 1 + 1 AS two, 3 FROM") == "SELECT 1 + 1 AS …")
        #expect(SavedQueries.autoName(for: "   ") == "Untitled query")
        #expect(SavedQueries.autoName(for: "SELECT * FROM " + String(repeating: "x", count: 200) + " WHERE 1").count <= 60)
    }

    @Test func corruptFileMovedAsideNotOverwritten() async throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("saved-queries.json")
        try "{ not json".write(to: file, atomically: true, encoding: .utf8)
        let store = SavedQueries(directory: dir)
        let r = try await store.load()
        #expect(r.queries.isEmpty)
        let moved = try #require(r.corruptFileMovedTo)
        #expect(try String(contentsOf: moved, encoding: .utf8) == "{ not json")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await store.add(name: "a", sql: "SELECT 1")
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(await store.lastLoadIssue == moved)
    }

    @Test func autoLoadOnFirstUseAlsoMovesCorruptFile() async throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("saved-queries.json")
        try "garbage".write(to: file, atomically: true, encoding: .utf8)
        let store = SavedQueries(directory: dir)
        try await store.add(name: "a", sql: "SELECT 1")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("saved-queries.json.corrupt-") })
        #expect(try await SavedQueries(directory: dir).all().count == 1)
    }

    @Test func unknownFieldsAreIgnored() async throws {
        let dir = tempDir()
        let id = UUID()
        let json = """
        {"version": 9, "future": true, "queries": [
          {"id": "\(id.uuidString)", "name": "n", "sql": "SELECT 1", "createdAt": "2024-01-01T00:00:00Z",
           "updatedAt": "2024-01-01T00:00:00Z", "useCount": 2, "colour": "red"}]}
        """
        try json.write(to: dir.appendingPathComponent("saved-queries.json"), atomically: true, encoding: .utf8)
        let r = try await SavedQueries(directory: dir).load()
        #expect(r.queries.count == 1 && r.queries[0].id == id && r.queries[0].useCount == 2)
        #expect(r.queries[0].folder == nil && r.queries[0].connectionID == nil)
    }

    @Test func emptyFileIsEmptyList() async throws {
        let dir = tempDir()
        try " \n".write(to: dir.appendingPathComponent("saved-queries.json"), atomically: true, encoding: .utf8)
        let r = try await SavedQueries(directory: dir).load()
        #expect(r.queries.isEmpty && r.corruptFileMovedTo == nil)
    }

    @Test func duplicateIDRejected() async throws {
        let store = SavedQueries(directory: tempDir())
        let q = SavedQuery(name: "a", sql: "SELECT 1")
        try await store.add(q)
        await expectDataArmError({ try await store.add(q) }) { if case .invalid = $0 { true } else { false } }
    }
}
