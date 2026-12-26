import Foundation
import Testing
@testable import DataArmCore

struct MetricsBoardStoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-boards-" + UUID().uuidString, isDirectory: true)
    }

    private func board(_ name: String = "B", connection: UUID? = nil) -> MetricsBoard {
        MetricsBoard(name: name, connectionID: connection,
                     widgets: [MetricsWidget(title: "W", kind: .bar, sql: "SELECT 1", refreshSeconds: 30,
                                             mapping: WidgetMapping(x: "a", y: ["b"]))],
                     inputs: [BoardInput(name: "c", kind: .choice(["x", "y"]), defaultValue: "x")])
    }

    @Test func roundTrip() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsBoardStore(directory: dir)
        let added = try await store.add(board("One"))
        let again = MetricsBoardStore(directory: dir)
        let loaded = try await again.load()
        #expect(loaded.boards.count == 1)
        #expect(loaded.boards[0].id == added.id)
        #expect(loaded.boards[0].widgets == added.widgets)
        #expect(loaded.boards[0].inputs == added.inputs)
    }

    @Test func modelIsCodableAndVersioned() throws {
        let b = board()
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        let data = try enc.encode(BoardFile(version: MetricsBoard.currentVersion, board: b))
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"version\":1"))
        let back = try JSONDecoder().decode(BoardFile.self, from: data)
        #expect(back.board.widgets == b.widgets)
    }

    @Test func refreshBelowFiveSecondsIsRaised() throws {
        #expect(MetricsWidget(title: "x", kind: .table, sql: "SELECT 1", refreshSeconds: 1).refreshSeconds == 5)
        var w = MetricsWidget(title: "x", kind: .table, sql: "SELECT 1", refreshSeconds: 60)
        w.refreshSeconds = 2
        #expect(w.refreshSeconds == 5)
        w.refreshSeconds = nil
        #expect(w.refreshSeconds == nil)
        let json = #"{"title":"x","kind":"table","sql":"SELECT 1","refreshSeconds":1}"#
        #expect(try JSONDecoder().decode(MetricsWidget.self, from: Data(json.utf8)).refreshSeconds == 5)
    }

    @Test func unknownFieldsAndMissingFieldsAreFine() throws {
        let json = #"{"version":1,"future":true,"board":{"name":"N","extra":1,"widgets":[{"title":"t","kind":"pie","sql":"SELECT 1","zzz":2}]}}"#
        let f = try JSONDecoder().decode(BoardFile.self, from: Data(json.utf8))
        #expect(f.board.name == "N" && f.board.widgets.count == 1 && f.board.widgets[0].kind == .pie)
    }

    @Test func updateRenameDuplicateDelete() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsBoardStore(directory: dir)
        var b = try await store.add(board("A"))
        b.widgets.append(MetricsWidget(title: "Second", kind: .table, sql: "SELECT 2"))
        let updated = try await store.update(b)
        #expect(updated.widgets.count == 2)
        try await store.rename(id: b.id, to: "  Renamed ")
        #expect(await store.board(id: b.id)?.name == "Renamed")
        await #expect(throws: DataArmError.self) { try await store.rename(id: b.id, to: "  ") }
        let copy = try await store.duplicate(id: b.id)
        #expect(copy.id != b.id && copy.name == "Renamed copy")
        #expect(Set(copy.widgets.map(\.id)).isDisjoint(with: b.widgets.map(\.id)))
        try await store.delete(id: b.id)
        let fresh = MetricsBoardStore(directory: dir)
        let loaded = try await fresh.load()
        #expect(loaded.boards.map(\.id) == [copy.id])
    }

    @Test func boardsForAConnectionIncludeGlobalOnes() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsBoardStore(directory: dir)
        let mine = UUID()
        try await store.add(board("global"))
        try await store.add(board("mine", connection: mine))
        try await store.add(board("other", connection: UUID()))
        let names = try await store.boards(for: mine).map(\.name).sorted()
        #expect(names == ["global", "mine"])
    }

    @Test func corruptFileIsMovedAside() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsBoardStore(directory: dir)
        try await store.add(board("good"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bad = dir.appendingPathComponent("bad.json")
        try Data("{ not json".utf8).write(to: bad)
        let loaded = try await MetricsBoardStore(directory: dir).load()
        #expect(loaded.boards.count == 1)
        #expect(loaded.corruptFilesMovedTo.count == 1)
        #expect(!FileManager.default.fileExists(atPath: bad.path))
        #expect(FileManager.default.fileExists(atPath: loaded.corruptFilesMovedTo[0].path))
    }

    @Test func exportAndImportShareOnlyTheBoard() async throws {
        let dir = tempDir()
        let other = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: other) }
        let store = MetricsBoardStore(directory: dir)
        let b = try await store.add(board("Shared", connection: UUID()))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try await store.exportBoard(id: b.id, to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains(b.connectionID!.uuidString))
        #expect(!text.contains("connectionID"))

        let theirs = MetricsBoardStore(directory: other)
        let imported = try await theirs.importBoard(from: file)
        #expect(imported.id != b.id)
        #expect(imported.connectionID == nil)
        #expect(imported.name == "Shared")
        #expect(imported.widgets.map(\.sql) == b.widgets.map(\.sql))
        // Same name twice gets a suffix.
        let again = try await theirs.importBoard(from: file)
        #expect(again.name == "Shared 2")
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("junk-\(UUID().uuidString).json")
        try Data("[1,2]".utf8).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        await #expect(throws: DataArmError.self) { try await theirs.importBoard(from: junk) }
    }

    @Test func layoutResolveMakesRoom() {
        func w(_ c: Int, _ r: Int, _ wd: Int, _ h: Int) -> MetricsWidget {
            MetricsWidget(title: "", kind: .table, sql: "SELECT 1", layout: WidgetLayout(column: c, row: r, width: wd, height: h))
        }
        let a = w(0, 0, 6, 2), b = w(6, 0, 6, 2), c = w(0, 2, 12, 2)
        // Move b on top of a: a gets pushed down, c below it.
        var moved = b
        moved.layout = WidgetLayout(column: 0, row: 0, width: 6, height: 2)
        let result = MetricsBoard.resolveLayout([a, moved, c], anchor: moved.id)
        let byID = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0.layout) })
        #expect(byID[moved.id]!.row == 0)
        #expect(byID[a.id]!.row == 2)
        for x in result { for y in result where x.id != y.id { #expect(!x.layout.overlaps(y.layout)) } }
        // Layout clamps to the grid.
        #expect(WidgetLayout(column: 11, row: -3, width: 6, height: 0) == WidgetLayout(column: 6, row: 0, width: 6, height: 1))
    }
}
