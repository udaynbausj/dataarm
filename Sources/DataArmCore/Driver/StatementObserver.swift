import Foundation

/// What a connection is for. The Services panel shows one session per connection and uses this for its icon.
public enum ConnectionKind: String, Sendable, CaseIterable {
    case console, table, schema, tool, export, check
}

/// One statement sent on any connection of a session. A `started` always comes first, then one `finished`
/// with the same `id`.
public enum StatementEvent: Sendable {
    case started(Started)
    case finished(Finished)

    public var id: UUID {
        switch self {
        case .started(let s): s.id
        case .finished(let f): f.id
        }
    }

    public struct Started: Sendable {
        public var id: UUID
        /// Stays the same for one `QueryConnection`, even if it quietly reconnects. Use it to group.
        public var source: UUID
        /// The server's thread id at the time.
        public var connectionID: UInt64
        public var label: String
        public var kind: ConnectionKind
        public var database: String?
        public var sql: String
        public var at: Date
        /// The user did not ask for this one (SET, USE, SHOW WARNINGS, KILL, tree reads, syntax checks).
        public var isInternal: Bool
    }

    public enum Outcome: Sendable, Equatable {
        case rows(Int)
        case affected(UInt64)
        case cancelled
        case error(code: Int, message: String)
    }

    public struct Finished: Sendable {
        public var id: UUID
        public var outcome: Outcome
        public var duration: Duration
        public var executionTime: Duration?
        public var fetchTime: Duration?
        public var bytes: UInt64?
        public var hitRowLimit: Bool
    }
}

/// Fans statement events out to any number of listeners. Costs one lock and a flag check when nobody listens,
/// and never waits for a listener: each listener has its own unbounded queue.
public final class StatementObserver: @unchecked Sendable {
    public static let maxSQLLength = 100_000

    private let lock = NSLock()
    private var listeners: [UUID: AsyncStream<StatementEvent>.Continuation] = [:]

    public init() {}

    public var hasListeners: Bool { lock.withLock { !listeners.isEmpty } }

    /// A new stream of events from now on. Ends when the consumer stops iterating.
    public func subscribe() -> AsyncStream<StatementEvent> {
        let key = UUID()
        let (stream, continuation) = AsyncStream<StatementEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.listeners.removeValue(forKey: key) }
        }
        lock.withLock { listeners[key] = continuation }
        return stream
    }

    /// `make` only runs when someone is listening.
    func emit(_ make: () -> StatementEvent) {
        let targets = lock.withLock { Array(listeners.values) }
        guard !targets.isEmpty else { return }
        let event = make()
        for t in targets { t.yield(event) }
    }

    // MARK: Helpers for the drivers

    func begin(source: UUID, connectionID: UInt64, label: String, kind: ConnectionKind, database: String?,
               sql: String, forceInternal: Bool = false) -> UUID {
        let id = UUID()
        emit {
            .started(.init(id: id, source: source, connectionID: connectionID, label: label, kind: kind,
                           database: database, sql: Self.clean(sql), at: Date(),
                           isInternal: forceInternal || kind == .check || kind == .schema || Self.isInternal(sql)))
        }
        return id
    }

    func end(_ id: UUID, outcome: StatementEvent.Outcome, duration: Duration, executionTime: Duration? = nil,
             fetchTime: Duration? = nil, bytes: UInt64? = nil, hitRowLimit: Bool = false) {
        emit {
            .finished(.init(id: id, outcome: outcome, duration: duration, executionTime: executionTime,
                            fetchTime: fetchTime, bytes: bytes, hitRowLimit: hitRowLimit))
        }
    }

    static func outcome(for error: Error) -> StatementEvent.Outcome {
        guard let e = error as? DataArmError else { return .error(code: 0, message: "\(error)") }
        switch e {
        case .cancelled: return .cancelled
        case .server(let code, _, let message): return .error(code: code, message: message)
        case .connectionFailed(let m), .authenticationFailed(let m), .tunnelFailed(let m), .connectionLost(let m),
             .io(let m), .invalid(let m):
            return .error(code: 0, message: m)
        case .blockedReadOnly(let statement):
            return .error(code: 0, message: "Blocked: this connection is read-only. \(statement)")
        }
    }

    // MARK: Text

    /// Hides what follows `IDENTIFIED BY` and `PASSWORD(`, and cuts very long text.
    static func clean(_ sql: String) -> String {
        var text = sql
        if text.count > maxSQLLength { text = String(text.prefix(maxSQLLength)) + "…" }
        let lower = text.lowercased()
        guard lower.contains("identified") || lower.contains("password(") else { return text }
        text = text.replacingOccurrences(
            of: #"(?i)(identified\s+(?:with\s+\w+\s+)?by\s+(?:random\s+password|)\s*)('(?:[^'\\]|\\.|'')*'|"(?:[^"\\]|\\.|"")*")"#,
            with: "$1'***'", options: .regularExpression)
        text = text.replacingOccurrences(
            of: #"(?i)(password\s*\(\s*)('(?:[^'\\]|\\.|'')*'|"(?:[^"\\]|\\.|"")*")"#,
            with: "$1'***'", options: .regularExpression)
        return text
    }

    /// Statements the IDE sends for itself. A connection of kind `check` or `schema` is always internal.
    static func isInternal(_ sql: String) -> Bool {
        var s = Substring(sql)
        while let c = s.first, c.isWhitespace || c == ";" { s = s.dropFirst() }
        let head = s.prefix(40).lowercased()
        let words = head.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == "`" }).map(String.init)
        guard let first = words.first else { return false }
        switch first {
        case "use", "kill", "prepare", "deallocate", "execute": return first != "execute"
        case "set":
            return words.dropFirst().first.map { ["autocommit", "session", "names", "sql_mode"].contains($0) } ?? false
        case "show": return words.dropFirst().first == "warnings"
        case "select":
            return head.contains("database()") && head.count < 25
        default: return false
        }
    }
}
