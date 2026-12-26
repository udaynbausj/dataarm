import Foundation
import Testing
@testable import DataArmCore

struct ProcessListParsingTests {
    @Test func humanDuration() {
        #expect(ProcessList.humanDuration(seconds: 0) == "0 s")
        #expect(ProcessList.humanDuration(seconds: 12) == "12 s")
        #expect(ProcessList.humanDuration(seconds: 59) == "59 s")
        #expect(ProcessList.humanDuration(seconds: 185) == "3 m 05 s")
        #expect(ProcessList.humanDuration(seconds: 3720) == "1 h 02 m")
        #expect(ProcessList.humanDuration(seconds: 2 * 86_400 + 3 * 3600) == "2 d 03 h")
        #expect(ProcessList.humanDuration(seconds: -4) == "0 s")
    }

    @Test func killStatements() {
        #expect(ProcessList.killStatement(id: 42, mode: .query) == "KILL QUERY 42")
        #expect(ProcessList.killStatement(id: 42, mode: .connection) == "KILL 42")
    }

    @Test func parsesRowsByColumnName() throws {
        func c(_ n: String) -> ResultColumn { ResultColumn(name: n, typeName: "TEXT", kind: .text) }
        let cols = ["INFO", "ID", "USER", "HOST", "DB", "COMMAND", "TIME", "STATE"].map(c)
        let rows: [Row] = [
            [.text("SELECT 1\nFROM t"), .text("7"), .text("root"), .text("h:1"), .null, .text("Query"), .text("12"), .text("executing")],
            [.null, .text("8"), .text("app"), .text("h:2"), .text("shop"), .text("Sleep"), .text("3"), .text("")],
            [.null, .text("x"), .text("bad"), .text(""), .null, .text(""), .text("0"), .null],
        ]
        let parsed = try ProcessList.parse(columns: cols, rows: rows)
        #expect(parsed.count == 2)
        #expect(parsed[0] == ProcessRow(id: 7, user: "root", host: "h:1", database: nil, command: "Query", seconds: 12,
                                        state: "executing", info: "SELECT 1\nFROM t"))
        #expect(parsed[0].firstLineOfInfo == "SELECT 1")
        #expect(parsed[1].isSleeping && parsed[1].state == nil && parsed[1].database == "shop")
        #expect(throws: DataArmError.self) { try ProcessList.parse(columns: [c("ID")], rows: []) }
    }
}

@Suite(.enabled(if: TestDB.available), .serialized)
struct ProcessListTests {
    @Test func seesAndKillsASleepingQuery() async throws {
        let session = try await TestDB.session()
        let reader = try await session.makeQueryConnection()
        let victim = try await session.makeQueryConnection()
        let victimID = await victim.connectionID

        let sleeper = Task { try await victim.run("SELECT SLEEP(20)") }
        var row: ProcessRow?
        for _ in 0..<40 {
            let snap = try await ProcessList.fetch(on: reader, session: session)
            if let r = snap.rows.first(where: { $0.id == victimID }), r.info?.contains("SLEEP(20)") == true { row = r; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let found = try #require(row)
        #expect(found.user == "root")
        #expect(found.database == "dataarm_shop")
        #expect(found.command == "Query")
        #expect(found.info == "SELECT SLEEP(20)")
        #expect(found.host.hasPrefix("172.") || found.host.contains(":") || found.host.hasPrefix("192."))

        let snap = try await ProcessList.fetch(on: reader, session: session)
        #expect(snap.ownIDs.contains(snap.readerID))

        let results = try await ProcessList.kill(ids: [victimID], mode: .query, on: reader, readOnly: false,
                                                 protecting: [snap.readerID], askedBy: .person)
        #expect(results == [ProcessKillResult(id: victimID, mode: .query, error: nil)])
        _ = try? await sleeper.value

        // Gone from the list as a running statement, but the connection still works.
        let after = try await ProcessList.fetch(on: reader, session: session)
        #expect(after.rows.first(where: { $0.id == victimID })?.info == nil)
        let ok = try await victim.run("SELECT 1")
        #expect(ok.rows == [[.text("1")]])
        await session.close()
    }

    @Test func killConnectionClosesIt() async throws {
        let session = try await TestDB.session()
        let reader = try await session.makeQueryConnection()
        let victim = try await session.makeQueryConnection()
        let victimID = await victim.connectionID
        _ = try await victim.run("SELECT 1")
        let results = try await ProcessList.kill(ids: [victimID], mode: .connection, on: reader, readOnly: false, askedBy: .person)
        #expect(results.map(\.succeeded) == [true])
        let after = try await ProcessList.fetch(on: reader, session: session)
        #expect(!after.rows.contains { $0.id == victimID })
        await session.close()
    }

    @Test func reportsPerIDErrorsAndProtectsOwnConnections() async throws {
        let session = try await TestDB.session()
        let reader = try await session.makeQueryConnection()
        let readerID = await reader.connectionID
        let results = try await ProcessList.kill(ids: [readerID, 4_000_000_000], mode: .query, on: reader,
                                                 readOnly: false, protecting: [readerID], askedBy: .person)
        #expect(results[0].error?.contains("own connections") == true)
        #expect(results[1].error?.contains("1094") == true)   // Unknown thread id
        _ = try await reader.run("SELECT 1")
        await session.close()
    }

    @Test func readOnlyProfilesCannotKill() async throws {
        let session = try await TestDB.session(readOnly: true)
        let reader = try await session.makeQueryConnection()
        await expectDataArmError({ try await ProcessList.kill(ids: [1], mode: .query, on: reader, readOnly: true) }) {
            if case .blockedReadOnly = $0 { return true }
            return false
        }
        await session.close()
    }

    @Test func normalUserSeesOnlyOwnRowsWithoutProcessPrivilege() async throws {
        let session = try await TestDB.session(user: "dataarm_ro", password: "dataarm_ro_pw")
        let reader = try await session.makeQueryConnection()
        let snap = try await ProcessList.fetch(on: reader, session: session)
        #expect(!snap.rows.isEmpty)
        #expect(snap.rows.allSatisfy { $0.user == "dataarm_ro" })
        await session.close()
    }
}
