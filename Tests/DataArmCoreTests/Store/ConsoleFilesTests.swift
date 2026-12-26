import Foundation
import Testing
@testable import DataArmCore

@Suite struct ConsoleFilesTests {
    private func folder(_ dir: URL = tempDir(), legacyConsoles: [URL] = [], legacyScratchpads: [URL] = []) -> (ConsoleFolder, URL, URL) {
        let trash = tempDir()
        let f = ConsoleFolder(directory: dir.appendingPathComponent("conn"), legacyConsoles: legacyConsoles,
                              legacyScratchpads: legacyScratchpads)
        f.trasher = { url in
            let dest = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
        return (f, dir.appendingPathComponent("conn"), trash)
    }

    @Test func fileHoldsExactText() throws {
        let (f, dir, _) = folder()
        let text = "SELECT 1;\r\n-- ünï\n"
        let p = try f.save(Scratchpad(title: "console.sql", text: text, order: 0))
        #expect(try String(contentsOf: dir.appendingPathComponent("console.sql"), encoding: .utf8) == text)
        #expect(p.title == "console.sql")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".index.json").path))
    }

    @Test func renameMovesFileAndKeepsId() throws {
        let (f, dir, _) = folder()
        let p = try f.save(Scratchpad(title: "console.sql", text: "SELECT 1", order: 0))
        let r = try f.update(p.id) { $0.title = "orders report"; $0.renamed = true }
        #expect(r?.title == "orders report.sql")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("console.sql").path))
        #expect(try String(contentsOf: dir.appendingPathComponent("orders report.sql"), encoding: .utf8) == "SELECT 1")
        #expect(f.get(p.id)?.id == p.id)
    }

    @Test func caseOnlyRenameWorks() throws {
        let (f, dir, _) = folder()
        let p = try f.save(Scratchpad(title: "a.sql", text: "x", order: 0))
        try f.update(p.id) { $0.title = "A.sql" }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains("A.sql"))
    }

    @Test func deleteMovesToTrashWithHistory() throws {
        let (f, dir, trash) = folder()
        let p = try f.save(Scratchpad(title: "console.sql", text: "SELECT 1", order: 0))
        ConsoleHistory(folder: f).snapshot(p.id, text: "SELECT 1", reason: .run)
        let gone = try f.remove(id: p.id)
        #expect(gone != nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("console.sql").path))
        let inTrash = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        #expect(inTrash.contains("console.sql") && inTrash.contains(p.id.uuidString))
        #expect(f.get(p.id) == nil)
    }

    @Test func namesAreSafeAndUniqueWithoutCase() throws {
        #expect(ConsoleNaming.withSuffix("a/b:c") == "a_b_c.sql")
        #expect(ConsoleNaming.withSuffix("..hidden") == "hidden.sql")
        #expect(ConsoleNaming.withSuffix("  x.SQL.sql ") == "x.sql")
        #expect(ConsoleNaming.withSuffix(" . ") == nil)
        #expect(ConsoleNaming.unique("Report.sql", taken: ["report.sql"]) == "Report_1.sql")
        let (f, _, _) = folder()
        _ = try f.save(Scratchpad(title: "Report.sql", text: "1", order: 0))
        let second = try f.save(Scratchpad(title: "report.sql", text: "2", order: 1))
        #expect(second.title == "report_1.sql")
        #expect(Set(f.names.map { $0.lowercased() }).count == 2)
    }

    @Test func indexRoundTripsMetadata() throws {
        let dir = tempDir()
        let (f, conn, _) = folder(dir)
        let id = UUID()
        let q = UUID()
        try f.save(Scratchpad(id: id, title: "console.sql", text: "SELECT 1", savedQueryID: q, order: 4, database: "shop",
                              renamed: false, isOpen: false, manualCommit: true, pinned: true))
        let again = ConsoleFolder(directory: conn)
        let p = try #require(again.get(id))
        #expect(p.text == "SELECT 1" && p.savedQueryID == q && p.order == 4 && p.database == "shop")
        #expect(p.isOpen == false && p.manualCommit == true && p.pinned)
    }

    @Test func outsideChangesAreFound() throws {
        let (f, dir, _) = folder()
        let p = try f.save(Scratchpad(title: "console.sql", text: "SELECT 1", order: 0))
        #expect(f.rescan().isEmpty)
        try "SELECT 2 -- edited elsewhere".write(to: dir.appendingPathComponent("console.sql"), atomically: true, encoding: .utf8)
        try "SELECT 3".write(to: dir.appendingPathComponent("by hand.sql"), atomically: true, encoding: .utf8)
        let scan = f.rescan()
        #expect(scan.changed == [p.id] && scan.added.count == 1)
        #expect(f.get(p.id)?.text == "SELECT 2 -- edited elsewhere")
        let added = try #require(f.get(scan.added[0]))
        #expect(added.title == "by hand.sql" && added.isOpen == false && added.text == "SELECT 3")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("by hand.sql"))
        #expect(f.rescan().removed == [added.id])
        // A stored file is its own change, not an outside one.
        _ = try f.update(p.id) { $0.text = "SELECT 9" }
        #expect(f.rescan().isEmpty)
    }

    @Test func migratesOldJsonKeepingEveryText() throws {
        let root = tempDir()
        let old = root.appendingPathComponent("consoles-x.json")
        let pads = [
            Scratchpad(title: "console.sql", text: "SELECT 1", order: 0, database: "shop"),
            Scratchpad(title: "my report.sql", text: "SELECT 'ü' /* c */", order: 1, renamed: true, isOpen: false),
            Scratchpad(title: "my report.sql", text: "dup name", order: 2, renamed: true),
        ]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(pads).write(to: old)
        let (f, _, _) = folder(root, legacyConsoles: [old])
        let all = f.all()
        #expect(all.count == 3 && f.migrationProblem == nil)
        for p in pads { #expect(f.get(p.id)?.text == p.text && f.get(p.id)?.database == p.database) }
        #expect(Set(all.map { $0.title.lowercased() }).count == 3)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func migrationOfOldScratchpadsRenamesLikeDataGrip() throws {
        let root = tempDir()
        let old = root.appendingPathComponent("scratchpads-x.json")
        let pads = [Scratchpad(title: "Query 1", text: "SELECT 1", order: 0, renamed: false),
                    Scratchpad(title: "refunds", text: "SELECT 2", order: 1, renamed: true)]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(pads).write(to: old)
        let (f, _, _) = folder(root, legacyScratchpads: [old])
        #expect(Set(f.names) == ["console.sql", "refunds.sql"])
    }

    @Test func unreadableOldFileStaysAndIsReported() throws {
        let root = tempDir()
        let old = root.appendingPathComponent("consoles-x.json")
        try "not json".write(to: old, atomically: true, encoding: .utf8)
        let (f, _, _) = folder(root, legacyConsoles: [old])
        #expect(f.all().isEmpty)
        #expect(f.migrationProblem != nil && FileManager.default.fileExists(atPath: old.path))
    }

    @Test func historySkipsDuplicatesThrottlesEditsAndPrunes() throws {
        let (f, _, _) = folder()
        let h = ConsoleHistory(folder: f)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(h.snapshot(id, text: "SELECT 1", reason: .run, now: t0))
        #expect(!h.snapshot(id, text: "SELECT 1", reason: .run, now: t0.addingTimeInterval(1)))
        #expect(!h.snapshot(id, text: "SELECT 2", reason: .edit, now: t0.addingTimeInterval(60)))
        #expect(h.snapshot(id, text: "SELECT 2", reason: .edit, now: t0.addingTimeInterval(301)))
        #expect(h.list(id).map(\.firstLine) == ["SELECT 2", "SELECT 1"])
        let first = try #require(h.list(id).last)
        h.setLabel(id, first, "keep me")
        for i in 0..<60 { h.snapshot(id, text: "SELECT \(i + 10)", reason: .run, now: t0.addingTimeInterval(1000 + Double(i))) }
        let list = h.list(id)
        #expect(list.count == ConsoleHistory.keep + 1)
        #expect(list.contains { $0.label == "keep me" })
        #expect(h.text(id, list[0]) == "SELECT 69")
        h.delete(id, first)
        #expect(!h.list(id).contains { $0.label == "keep me" })
    }
}
