import Foundation

/// One line of the server's process list.
public struct ProcessRow: Hashable, Sendable, Identifiable {
    public var id: UInt64
    public var user: String
    public var host: String
    public var database: String?
    public var command: String
    /// Seconds the thread has been in its current state.
    public var seconds: Int
    public var state: String?
    /// The full statement, if the thread is running one.
    public var info: String?

    public init(id: UInt64, user: String, host: String, database: String? = nil, command: String,
                seconds: Int, state: String? = nil, info: String? = nil) {
        self.id = id
        self.user = user
        self.host = host
        self.database = database
        self.command = command
        self.seconds = seconds
        self.state = state
        self.info = info
    }

    public var isSleeping: Bool { command == "Sleep" }

    /// First non-empty line of the statement, trimmed. Empty when there is no statement.
    public var firstLineOfInfo: String {
        guard let info else { return "" }
        for line in info.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        return ""
    }
}

public enum ProcessKillMode: String, Sendable, CaseIterable {
    /// Stops the running statement; the connection stays.
    case query
    /// Closes the connection.
    case connection
}

public struct ProcessKillResult: Sendable, Equatable {
    public var id: UInt64
    public var mode: ProcessKillMode
    /// Nil when the server accepted the kill.
    public var error: String?
    public var succeeded: Bool { error == nil }

    public init(id: UInt64, mode: ProcessKillMode, error: String? = nil) {
        self.id = id
        self.mode = mode
        self.error = error
    }
}

public struct ProcessSnapshot: Sendable {
    public var rows: [ProcessRow]
    /// Server ids of the connections this app is known to own (including the one that read the list).
    public var ownIDs: Set<UInt64>
    /// Id of the connection that read the list. Never offered for kill.
    public var readerID: UInt64
    public var fetchedAt: Date
    public var duration: Duration
}

/// Connections the tools in this folder opened. The process list marks them "this app".
public actor OwnConnections {
    public static let shared = OwnConnections()
    private var ids: Set<UInt64> = []
    public func add(_ id: UInt64) { ids.insert(id) }
    public func remove(_ id: UInt64) { ids.remove(id) }
    public func all() -> Set<UInt64> { ids }
}

public enum ProcessList {
    public static let query =
        "SELECT ID, USER, HOST, DB, COMMAND, TIME, STATE, INFO FROM information_schema.PROCESSLIST ORDER BY ID"

    /// Reads the list on `connection`. `session` supplies the id of the control connection.
    public static func fetch(on connection: QueryConnection, session: Session?) async throws -> ProcessSnapshot {
        let result = try await connection.run(query)
        let rows = try parse(columns: result.columns, rows: result.rows)
        let reader = await connection.connectionID
        await OwnConnections.shared.add(reader)
        var own: Set<UInt64> = [reader]
        own.formUnion(await OwnConnections.shared.all())
        if let session, let control = await session.controlConnectionID { own.insert(control) }
        return ProcessSnapshot(rows: rows, ownIDs: own, readerID: reader, fetchedAt: Date(), duration: result.duration)
    }

    /// Reads the rows by column name, so the order of the columns does not matter.
    public static func parse(columns: [ResultColumn], rows: [Row]) throws -> [ProcessRow] {
        func index(_ name: String) throws -> Int {
            guard let i = columns.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw DataArmError.invalid("The process list has no \(name) column.")
            }
            return i
        }
        let iID = try index("ID"), iUser = try index("USER"), iHost = try index("HOST"), iDB = try index("DB")
        let iCmd = try index("COMMAND"), iTime = try index("TIME"), iState = try index("STATE"), iInfo = try index("INFO")
        var out: [ProcessRow] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            guard let id = text(row, iID).flatMap({ UInt64($0) }) else { continue }
            out.append(ProcessRow(
                id: id,
                user: text(row, iUser) ?? "",
                host: text(row, iHost) ?? "",
                database: text(row, iDB),
                command: text(row, iCmd) ?? "",
                seconds: text(row, iTime).flatMap { Int($0) } ?? 0,
                state: text(row, iState).flatMap { $0.isEmpty ? nil : $0 },
                info: text(row, iInfo)))
        }
        return out
    }

    private static func text(_ row: Row, _ i: Int) -> String? {
        guard i < row.count else { return nil }
        switch row[i] {
        case .null: return nil
        case .text(let s): return s
        case .bytes(let d): return String(decoding: d, as: UTF8.self)
        }
    }

    // MARK: Kill

    /// `KILL QUERY 42` or `KILL 42`. The id is a number, so there is nothing to quote.
    public static func killStatement(id: UInt64, mode: ProcessKillMode) -> String {
        switch mode {
        case .query: return "KILL QUERY \(id)"
        case .connection: return "KILL \(id)"
        }
    }

    /// Sends one kill per id and reports each result. Ids in `protecting` are refused here, so a bug in the UI
    /// cannot kill the process-list connection or another connection of this app by mistake.
    /// A read-only profile cannot kill at all: the server's read-only transaction setting does not stop KILL.
    public static func kill(ids: [UInt64], mode: ProcessKillMode, on connection: QueryConnection,
                            readOnly: Bool, protecting: Set<UInt64> = [],
                            askedBy: AskedBy = .dataarm) async throws -> [ProcessKillResult] {
        if readOnly { throw DataArmError.blockedReadOnly(statement: killStatement(id: ids.first ?? 0, mode: mode)) }
        var results: [ProcessKillResult] = []
        for id in ids {
            if protecting.contains(id) {
                results.append(ProcessKillResult(id: id, mode: mode, error: "This is one of this app's own connections."))
                continue
            }
            do {
                _ = try await connection.run(killStatement(id: id, mode: mode), askedBy: askedBy)
                results.append(ProcessKillResult(id: id, mode: mode, error: nil))
            } catch let e as DataArmError {
                results.append(ProcessKillResult(id: id, mode: mode, error: describe(e)))
            } catch {
                results.append(ProcessKillResult(id: id, mode: mode, error: error.localizedDescription))
            }
        }
        return results
    }

    /// The text to show for an error. Same wording the app shell uses.
    public static func describe(_ e: DataArmError) -> String {
        switch e {
        case .server(let code, _, let message): return "\(message) (error \(code))"
        case .connectionFailed(let m), .authenticationFailed(let m), .tunnelFailed(let m),
             .connectionLost(let m), .io(let m), .invalid(let m): return m
        case .cancelled: return "Cancelled."
        case .blockedReadOnly: return "This connection is read-only."
        }
    }

    // MARK: Text

    /// `12 s`, `3 m 05 s`, `1 h 02 m`, `2 d 03 h`.
    public static func humanDuration(seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) m " + two(s % 60) + " s" }
        if s < 86_400 { return "\(s / 3600) h " + two((s % 3600) / 60) + " m" }
        return "\(s / 86_400) d " + two((s % 86_400) / 3600) + " h"
    }

    private static func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
}
