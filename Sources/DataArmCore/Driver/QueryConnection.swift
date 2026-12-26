import Foundation
import MySQLNIO

/// One server connection for one tab. Has its own current database and its own transaction.
public actor QueryConnection {
    private let session: Session
    private var connection: ServerConnection?
    private var running: RunningQuery?
    private var closed = false
    /// The server said a transaction is open (from the last status flags we saw).
    public private(set) var inTransaction = false
    /// The connection was found dead and quietly reopened, and nobody has been told yet.
    private var reopenedQuietly = false

    public private(set) var currentDatabase: String?
    /// The server's id for this connection. Changes if the connection is quietly reopened.
    public private(set) var connectionID: UInt64

    /// Ping before a query when the connection has been idle this long, so a connection that a
    /// firewall dropped is found before the query, not after a long wait.
    var idlePingAfter: Duration = .seconds(60)

    /// Tests use a shorter idle time.
    public func setIdlePingAfter(_ value: Duration) { idlePingAfter = value }

    /// Name and purpose, for the statement observer. The syntax checker flips its connection to `.check`.
    public nonisolated let identity: ConnectionIdentity

    init(session: Session, connection: ServerConnection, database: String?,
         label: String = "console", kind: ConnectionKind = .console) {
        self.identity = ConnectionIdentity(label: label, kind: kind)
        self.session = session
        self.connection = connection
        self.connectionID = connection.id
        self.currentDatabase = database
    }

    // MARK: Run

    /// Runs one statement. With `rowLimit`, keeps at most that many rows and sets `hitRowLimit`
    /// when the server had more; the rest are stopped on the server and never read into memory.
    ///
    /// A statement that is not a read is sent only with `askedBy: .person`, which the call site passes when a
    /// person asked for that exact action. With the default it throws before anything is sent.
    public func run(_ sql: String, rowLimit: Int? = nil, askedBy: AskedBy = .dataarm) async throws -> StatementResult {
        try WriteGuard.check(sql, askedBy: askedBy)
        return try await runObserved(sql, rowLimit: rowLimit)
    }

    /// Ends the transaction that a plain read left open, so the next read sees current data. This is DataArm's own
    /// COMMIT, so the caller must have checked that nothing is pending. Sends nothing when the server says no
    /// transaction is open.
    public func endReadSnapshot() async throws {
        guard inTransaction else { return }
        do {
            _ = try await runObserved("COMMIT", rowLimit: nil)
        } catch {
            // Nobody saw an error, so the next run says the connection had to be reopened.
            if case DataArmError.connectionLost = error { reopenedQuietly = true }
            throw error
        }
    }

    /// True once after the connection was found dead (idle too long) and quietly reopened. Session settings,
    /// temporary tables and locks of the old connection are gone.
    public func takeReopenNotice() -> Bool {
        defer { reopenedQuietly = false }
        return reopenedQuietly
    }

    /// Finds out now whether the connection is alive and reopens it if not, so `connectionID` is the id
    /// the next statement will run on.
    public func ensureLive() async throws {
        _ = try await begin()
    }

    private func runObserved(_ sql: String, rowLimit: Int?) async throws -> StatementResult {
        let observer = session.observer
        let id = observer.begin(source: identity.source, connectionID: connectionID, label: identity.label,
                                kind: identity.kind, database: currentDatabase, sql: sql)
        let start = ContinuousClock.now
        do {
            let r = try await runUnobserved(sql, rowLimit: rowLimit)
            observer.end(id, outcome: r.returnsRows ? .rows(r.rows.count) : .affected(r.affectedRows),
                         duration: r.duration, executionTime: r.executionTime, fetchTime: r.fetchTime,
                         bytes: r.bytesReceived, hitRowLimit: r.hitRowLimit)
            return r
        } catch {
            observer.end(id, outcome: StatementObserver.outcome(for: error), duration: ContinuousClock.now - start)
            throw error
        }
    }

    private func runUnobserved(_ sql: String, rowLimit: Int?) async throws -> StatementResult {
        let connection = try await begin()
        defer { running = nil }
        let start = ContinuousClock.now
        let command = QueryCommand(sql: sql, mode: .collect(limit: rowLimit))
        let query = RunningQuery(session: session, connectionID: connection.id, command: command,
                                 eventLoop: connection.eventLoop)
        running = query
        command.onLimitReached = { query.kill() }

        let outcome: Result<Void, DataArmError> = await withTaskCancellationHandler {
            do {
                try await connection.send(command)
                return .success(())
            } catch {
                return .failure(ServerConnection.mapRunError(error))
            }
        } onCancel: {
            query.cancel()
        }
        await query.waitForKill()
        let duration = ContinuousClock.now - start

        switch outcome {
        case .failure(let error):
            try handleFailure(error, query: query, hitRowLimit: command.hitRowLimit)
        case .success:
            noteStatus(command.summary.status)
            // KILL QUERY on SLEEP() and some others makes them return normally, so a cancelled
            // query that returns rows is still reported as cancelled.
            if query.cancelRequested && !command.columns.isEmpty { throw DataArmError.cancelled }
        }

        if Self.changesDatabase(sql) { await refreshDatabase(connection) }
        var result = StatementResult(
            sql: sql,
            columns: command.columns,
            rows: command.rows,
            affectedRows: command.summary.affectedRows,
            lastInsertID: command.summary.lastInsertID == 0 ? nil : command.summary.lastInsertID,
            warningCount: Int(command.summary.warnings),
            duration: duration,
            hitRowLimit: command.hitRowLimit
        )
        // When the row limit was hit, fetch time and bytes stop at the limit; `duration` still
        // includes the drain and the KILL that follow.
        result.executionTime = command.executionTime
        result.fetchTime = command.fetchTime
        result.bytesReceived = command.bytesReceived
        return result
    }

    /// Runs one statement and hands its rows out in batches of about 1,000 without keeping them.
    /// Reading from the server pauses while `onRows` is busy, so memory stays flat.
    /// If `onRows` throws, the query is stopped and that error is rethrown.
    public func stream(
        _ sql: String,
        askedBy: AskedBy = .dataarm,
        onColumns: @escaping @Sendable ([ResultColumn]) async throws -> Void,
        onRows: @escaping @Sendable ([Row]) async throws -> Void
    ) async throws -> StreamOutcome {
        try WriteGuard.check(sql, askedBy: askedBy)
        let observer = session.observer
        let id = observer.begin(source: identity.source, connectionID: connectionID, label: identity.label,
                                kind: identity.kind, database: currentDatabase, sql: sql)
        let start = ContinuousClock.now
        do {
            let o = try await streamUnobserved(sql, onColumns: onColumns, onRows: onRows)
            observer.end(id, outcome: .rows(Int(o.rows)), duration: o.duration, executionTime: o.executionTime,
                         fetchTime: o.fetchTime, bytes: o.bytesReceived)
            return o
        } catch {
            observer.end(id, outcome: StatementObserver.outcome(for: error), duration: ContinuousClock.now - start)
            throw error
        }
    }

    private func streamUnobserved(
        _ sql: String,
        onColumns: @escaping @Sendable ([ResultColumn]) async throws -> Void,
        onRows: @escaping @Sendable ([Row]) async throws -> Void
    ) async throws -> StreamOutcome {
        let connection = try await begin()
        defer { running = nil }
        let start = ContinuousClock.now
        let pipe = RowPipe(channel: connection.channel)
        let command = QueryCommand(sql: sql, mode: .stream(pipe))
        let query = RunningQuery(session: session, connectionID: connection.id, command: command,
                                 eventLoop: connection.eventLoop, pipe: pipe)
        running = query
        lastPipe = pipe

        let sent = connection.mysql.send(command, logger: ServerConnection.quietLogger)
        sent.whenComplete { result in
            switch result {
            case .success: pipe.finish(nil)
            case .failure(let error): pipe.finish(ServerConnection.mapRunError(error))
            }
        }

        var delivered: UInt64 = 0
        var consumerError: Error?
        var queryError: DataArmError?
        await withTaskCancellationHandler {
            do {
                for try await event in pipe.events {
                    guard consumerError == nil, !query.cancelRequested else {
                        if case .rows = event { pipe.consumed() }
                        continue
                    }
                    do {
                        switch event {
                        case .columns(let columns):
                            try await onColumns(columns)
                        case .rows(let rows):
                            delivered += UInt64(rows.count)
                            try await onRows(rows)
                            pipe.consumed()
                        }
                    } catch {
                        consumerError = error
                        query.stop()
                    }
                }
            } catch {
                queryError = (error as? DataArmError) ?? ServerConnection.mapRunError(error)
            }
        } onCancel: {
            query.cancel()
        }
        // The event stream can end early when the task is cancelled; wait for the server to finish.
        _ = try? await sent.get()
        await query.waitForKill()
        let duration = ContinuousClock.now - start
        noteStatus(command.summary.status)

        if query.cancelRequested {
            if let queryError, case .connectionLost = queryError { markLost() }
            throw DataArmError.cancelled
        }
        if let consumerError { throw consumerError }
        if let queryError {
            try handleFailure(queryError, query: query, hitRowLimit: false)
        }
        return (rows: delivered, duration: duration,
                executionTime: command.executionTime ?? .zero, fetchTime: command.fetchTime ?? .zero,
                bytesReceived: command.bytesReceived)
    }

    /// The pipe of the last stream. Tests read its back-pressure numbers.
    var lastPipe: RowPipe?

    /// Stops the running query with `KILL QUERY` sent on the session's control connection.
    /// The running `run`/`stream` throws `DataArmError.cancelled`; this connection stays usable.
    public func cancel() async {
        guard let running, running !== RunningQuery.placeholder else { return }
        running.cancel()
        await running.waitForKill()
    }

    /// Makes `database` the current database for this tab.
    /// `SHOW WARNINGS` for the last statement. Call it right after that statement, before
    /// anything else runs here: the next statement replaces the list.
    public func warnings() async throws -> [ServerWarning] {
        try await run("SHOW WARNINGS").rows.map { row in
            func text(_ i: Int) -> String {
                guard i < row.count else { return "" }
                switch row[i] {
                case .null: return ""
                case .text(let s): return s
                case .bytes(let d): return String(decoding: d, as: UTF8.self)
                }
            }
            return ServerWarning(level: ServerWarning.Level(rawValue: text(0)) ?? .warning,
                                 code: Int(text(1)) ?? 0, message: text(2))
        }
    }

    public func use(database: String) async throws {
        _ = try await run("USE " + SQLQuote.identifier(database))
        currentDatabase = database
    }

    public func close() async {
        closed = true
        let c = connection
        connection = nil
        // A running query on a closed tab is abandoned: drop the socket, do not wait for the query.
        if running != nil { await c?.drop() } else { await c?.close() }
        await session.forget(self)
    }

    // MARK: Helpers

    /// Checks nothing else is running and returns a live connection, reopening it once, quietly,
    /// if it died while idle.
    private func begin() async throws -> ServerConnection {
        if closed { throw DataArmError.invalid("This tab's connection is closed.") }
        if running != nil { throw DataArmError.invalid("A query is already running in this tab.") }
        if Task.isCancelled { throw DataArmError.cancelled }
        // Hold the slot while we may reconnect, so a second call cannot slip in.
        let placeholder = RunningQuery.placeholder
        running = placeholder
        defer { if running === placeholder { running = nil } }

        if let c = connection {
            if c.isOpen {
                if ContinuousClock.now - c.lastUsed < idlePingAfter { return c }
                if await c.ping(timeout: .seconds(5)) { return c }
                await c.close()
            }
            // Said once, with the first run on the new connection, even if opening it fails this time.
            reopenedQuietly = true
        }
        connection = nil
        if closed { throw DataArmError.invalid("This tab's connection is closed.") }
        if inTransaction {
            inTransaction = false
            reopenedQuietly = false // the error below says it already
            throw DataArmError.connectionLost(
                "The connection was lost while a transaction was open. The server rolled it back.")
        }
        let fresh = try await session.openServerConnection(database: currentDatabase)
        if closed {
            // The tab was closed while we were connecting: nobody will use this one.
            await fresh.drop()
            throw DataArmError.invalid("This tab's connection is closed.")
        }
        connection = fresh
        connectionID = fresh.id
        return fresh
    }

    private func handleFailure(_ error: DataArmError, query: RunningQuery, hitRowLimit: Bool) throws {
        switch error {
        case .connectionLost:
            markLost()
            throw error
        case .server(let code, _, _) where code == 1317: // query interrupted
            if query.cancelRequested { throw DataArmError.cancelled }
            if hitRowLimit { return } // we stopped it ourselves at the row limit
            throw error
        default:
            if query.cancelRequested { throw DataArmError.cancelled }
            throw error
        }
    }

    private func markLost() {
        inTransaction = false
        let c = connection
        connection = nil
        if let c { Task { await c.close() } }
    }

    private func noteStatus(_ status: UInt16) {
        inTransaction = status & ServerStatus.inTransaction != 0
    }

    private func refreshDatabase(_ connection: ServerConnection) async {
        if let rows = try? await connection.execute("SELECT DATABASE()"), let first = rows.first?.first {
            if case .text(let name) = first { currentDatabase = name } else { currentDatabase = nil }
        }
    }

    /// A `USE` typed in the editor changes the database; we ask the server what it is now.
    static func changesDatabase(_ sql: String) -> Bool {
        let trimmed = sql.drop(while: { $0.isWhitespace })
        guard trimmed.count > 3, trimmed.prefix(3).lowercased() == "use" else { return false }
        let next = trimmed.dropFirst(3).first!
        return next.isWhitespace || next == "`"
    }
}

/// Who a connection is, for the statement observer. Changeable from any thread.
public final class ConnectionIdentity: @unchecked Sendable {
    public let source = UUID()
    private let lock = NSLock()
    private var _label: String
    private var _kind: ConnectionKind
    init(label: String, kind: ConnectionKind) { _label = label; _kind = kind }
    public var label: String { lock.withLock { _label } }
    public var kind: ConnectionKind { lock.withLock { _kind } }
    public func set(label: String? = nil, kind: ConnectionKind? = nil) {
        lock.withLock { if let label { _label = label }; if let kind { _kind = kind } }
    }
}

/// What `stream` returns. Execution is statement sent to first byte; fetch is first byte to the
/// last packet off the wire, so it includes time the reader held the stream back. `duration` also
/// covers the reader finishing the last few batches after that.
public typealias StreamOutcome = (rows: UInt64, duration: Duration, executionTime: Duration,
                                  fetchTime: Duration, bytesReceived: UInt64)

/// State shared between a running query, `cancel()` and the event loop.
final class RunningQuery: @unchecked Sendable {
    private let lock = NSLock()
    private let session: Session?
    private let connectionID: UInt64
    private weak var command: QueryCommand?
    private let eventLoop: (any EventLoop)?
    private let pipe: RowPipe?
    private var killTask: Task<Void, Never>?
    private var _cancelRequested = false

    static let placeholder = RunningQuery()

    private init() {
        session = nil
        connectionID = 0
        eventLoop = nil
        pipe = nil
    }

    init(session: Session, connectionID: UInt64, command: QueryCommand, eventLoop: any EventLoop, pipe: RowPipe? = nil) {
        self.session = session
        self.connectionID = connectionID
        self.command = command
        self.eventLoop = eventLoop
        self.pipe = pipe
    }

    var cancelRequested: Bool { lock.withLock { _cancelRequested } }

    /// User cancel or task cancel.
    func cancel() {
        lock.withLock { _cancelRequested = true }
        stop()
    }

    /// Stop reading rows and stop the query on the server.
    func stop() {
        if let eventLoop, let command {
            eventLoop.execute { command.discardRest = true }
        }
        pipe?.stop()
        kill()
    }

    /// Sends `KILL QUERY` once.
    func kill() {
        guard let session else { return }
        let id = connectionID
        lock.withLock {
            if killTask == nil {
                killTask = Task { await session.killQuery(id) }
            }
        }
    }

    /// A late `KILL QUERY` would hit this tab's next query, so a query never returns while one
    /// is still on its way.
    func waitForKill() async {
        let task = lock.withLock { killTask }
        await task?.value
    }
}
