import Foundation
import Testing
@testable import DataArmCore

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ConnectionStoreTests {
    @Test func startsEmptyAndCreatesFolderOnFirstSave() async throws {
        let dir = tempDir().appendingPathComponent("nested/deeper")
        let store = ConnectionStore(directory: dir)
        let r = try await store.load()
        #expect(r.profiles.isEmpty && r.corruptFileMovedTo == nil)
        try await store.add(ConnectionProfile(name: "a"))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("connections.json").path))
    }

    @Test func addSurvivesReload() async throws {
        let dir = tempDir()
        let p = ConnectionProfile(name: "orders", group: "Prod", environment: .production, color: .red, host: "db.example.test",
                                  port: 3307, user: "reader", database: "orders", tls: .verifyFull,
                                  ssh: SSHTunnelConfig(host: "jump.example.test", user: "me", keyPath: "~/.ssh/k"), readOnly: true)
        try await ConnectionStore(directory: dir).add(p)
        let again = ConnectionStore(directory: dir)
        let r = try await again.load()
        #expect(r.profiles == [p])
    }

    @Test func keepsUserOrder() async throws {
        let dir = tempDir()
        let store = ConnectionStore(directory: dir)
        let names = ["c", "a", "b"]
        for n in names { try await store.add(ConnectionProfile(name: n)) }
        let r = try await ConnectionStore(directory: dir).load()
        #expect(r.profiles.map(\.name) == names)
    }

    @Test func updateAndDelete() async throws {
        let store = ConnectionStore(directory: tempDir())
        var p = ConnectionProfile(name: "a")
        let q = ConnectionProfile(name: "b")
        try await store.add(p); try await store.add(q)
        p.name = "renamed"; p.host = "h"
        try await store.update(p)
        #expect(await store.profile(id: p.id)?.name == "renamed")
        try await store.delete(id: q.id)
        #expect(await store.profiles.map(\.name) == ["renamed"])
        await #expect(throws: DataArmError.self) { try await store.update(q) }
        try await store.delete(id: q.id)   // deleting twice is fine
    }

    @Test func addingSameIDTwiceIsRejected() async throws {
        let store = ConnectionStore(directory: tempDir())
        let p = ConnectionProfile(name: "a")
        try await store.add(p)
        await #expect(throws: DataArmError.self) { try await store.add(p) }
    }

    @Test func duplicateGoesRightAfterWithNewIDAndName() async throws {
        let store = ConnectionStore(directory: tempDir())
        let a = ConnectionProfile(name: "a", host: "h1"), b = ConnectionProfile(name: "b")
        try await store.add(a); try await store.add(b)
        let c1 = try await store.duplicate(id: a.id)
        let c2 = try await store.duplicate(id: a.id)
        #expect(c1.id != a.id && c1.host == "h1")
        #expect(c1.name == "a copy" && c2.name == "a copy 2")
        #expect(await store.profiles.map(\.name) == ["a", "a copy 2", "a copy", "b"])
        await #expect(throws: DataArmError.self) { try await store.duplicate(id: UUID()) }
    }

    @Test func move() async throws {
        let store = ConnectionStore(directory: tempDir())
        let ps = ["a", "b", "c", "d"].map { ConnectionProfile(name: $0) }
        for p in ps { try await store.add(p) }
        try await store.move(id: ps[3].id, to: 0)
        #expect(await store.profiles.map(\.name) == ["d", "a", "b", "c"])
        try await store.move(id: ps[3].id, to: 2)
        #expect(await store.profiles.map(\.name) == ["a", "b", "d", "c"])
        try await store.move(id: ps[0].id, to: 99)
        #expect(await store.profiles.map(\.name) == ["b", "d", "c", "a"])
        try await store.move(id: ps[0].id, to: -5)
        #expect(await store.profiles.map(\.name) == ["a", "b", "d", "c"])
        try await store.move(id: UUID(), to: 0)
        #expect(await store.profiles.count == 4)
    }

    @Test func groupsInOrderOfFirstUse() async throws {
        let store = ConnectionStore(directory: tempDir())
        try await store.add(ConnectionProfile(name: "1", group: "Prod"))
        try await store.add(ConnectionProfile(name: "2"))
        try await store.add(ConnectionProfile(name: "3", group: "Dev"))
        try await store.add(ConnectionProfile(name: "4", group: "Prod"))
        try await store.add(ConnectionProfile(name: "5", group: ""))
        #expect(await store.groups == ["Prod", "Dev"])
    }

    @Test func unknownFutureFieldsDoNotBreakLoading() async throws {
        let dir = tempDir()
        let id = UUID()
        let json = """
        {"version": 7, "somethingNew": {"a": 1}, "profiles": [
          {"id": "\(id.uuidString)", "name": "x", "environment": "staging", "color": "blue", "host": "h", "port": 3306,
           "user": "u", "tls": "required", "readOnly": false, "futureField": [1,2,3], "ssh": null}
        ]}
        """
        try Data(json.utf8).write(to: dir.appendingPathComponent("connections.json"))
        let r = try await ConnectionStore(directory: dir).load()
        #expect(r.corruptFileMovedTo == nil)
        #expect(r.profiles.count == 1 && r.profiles[0].id == id && r.profiles[0].tls == .required)
    }

    @Test func plainArrayFileIsAccepted() async throws {
        let dir = tempDir()
        let p = ConnectionProfile(name: "x")
        try JSONEncoder().encode([p]).write(to: dir.appendingPathComponent("connections.json"))
        #expect(try await ConnectionStore(directory: dir).load().profiles == [p])
    }

    @Test func corruptFileIsMovedAsideNotOverwritten() async throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("connections.json")
        let garbage = "{ this is not json "
        try Data(garbage.utf8).write(to: file)
        let store = ConnectionStore(directory: dir)
        let r = try await store.load()
        #expect(r.profiles.isEmpty)
        let moved = try #require(r.corruptFileMovedTo)
        #expect(moved.lastPathComponent.hasPrefix("connections.json.corrupt-"))
        #expect(try String(contentsOf: moved, encoding: .utf8) == garbage)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(await store.lastLoadIssue == moved)
        // Saving afterwards writes a fresh file and keeps the old one.
        try await store.add(ConnectionProfile(name: "new"))
        #expect(try String(contentsOf: moved, encoding: .utf8) == garbage)
        #expect(try await ConnectionStore(directory: dir).load().profiles.count == 1)
    }

    @Test func wrongShapeCountsAsCorrupt() async throws {
        let dir = tempDir()
        try Data("{\"profiles\": [{\"name\": 5}]}".utf8).write(to: dir.appendingPathComponent("connections.json"))
        let r = try await ConnectionStore(directory: dir).load()
        #expect(r.corruptFileMovedTo != nil)
    }

    @Test func addOnCorruptFileDoesNotLoseTheOldFile() async throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("connections.json")
        try Data("garbage".utf8).write(to: file)
        // No explicit load(): add() must load first, move the bad file aside, and then save.
        let store = ConnectionStore(directory: dir)
        try await store.add(ConnectionProfile(name: "x"))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(siblings.contains { $0.hasPrefix("connections.json.corrupt-") })
    }

    @Test func emptyFileIsFine() async throws {
        let dir = tempDir()
        try Data().write(to: dir.appendingPathComponent("connections.json"))
        let r = try await ConnectionStore(directory: dir).load()
        #expect(r.corruptFileMovedTo == nil && r.profiles.isEmpty)
    }

    @Test func addIfMissingSkipsKnownIDs() async throws {
        let store = ConnectionStore(directory: tempDir())
        let a = ConnectionProfile(name: "a")
        try await store.add(a)
        let added = try await store.addIfMissing([a, ConnectionProfile(name: "b")])
        #expect(added == 1)
        #expect(await store.profiles.count == 2)
    }

    @Test func noTempFilesLeftBehind() async throws {
        let dir = tempDir()
        let store = ConnectionStore(directory: dir)
        for i in 0..<20 { try await store.add(ConnectionProfile(name: "p\(i)")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["connections.json"])
    }

    @Test func fileNeverContainsAPassword() async throws {
        let dir = tempDir()
        let store = ConnectionStore(directory: dir)
        try await store.add(ConnectionProfile(name: "x"))
        let text = try String(contentsOf: dir.appendingPathComponent("connections.json"), encoding: .utf8).lowercased()
        #expect(!text.contains("password"))
    }

    @Test func defaultDirectoryIsApplicationSupportDataArm() {
        #expect(ConnectionStore.defaultDirectory.path.hasSuffix("/Library/Application Support/DataArm"))
    }
}
