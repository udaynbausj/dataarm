import Foundation

/// One problem shown to the person: what kind, the MySQL error number, and when. Never the message text,
/// because MySQL messages quote table names and SQL.
public struct ProblemEntry: Equatable, Sendable {
    public let time: Date
    public let kind: String
    /// The MySQL error number, or nil when the problem has none.
    public let code: Int?

    public init(time: Date, kind: String, code: Int?) {
        self.time = time
        self.kind = kind
        self.code = code
    }
}

/// The last problems, in memory only. Gone when the app quits.
public final class ProblemLog: @unchecked Sendable {
    public static let shared = ProblemLog()
    public static let capacity = 20

    private let lock = NSLock()
    private var entries: [ProblemEntry] = []

    public init() {}

    /// Records an error. Cancel is not a problem. The same kind and number twice within a second is one
    /// problem: the UI reads the same error's text more than once.
    public func record(_ error: Error, now: Date = Date()) {
        let entry: ProblemEntry
        if let e = error as? DataArmError {
            switch e {
            case .cancelled: return
            case .server(let code, _, _): entry = ProblemEntry(time: now, kind: "server", code: code)
            case .connectionFailed: entry = ProblemEntry(time: now, kind: "connection-failed", code: nil)
            case .authenticationFailed: entry = ProblemEntry(time: now, kind: "authentication-failed", code: nil)
            case .tunnelFailed: entry = ProblemEntry(time: now, kind: "tunnel-failed", code: nil)
            case .connectionLost: entry = ProblemEntry(time: now, kind: "connection-lost", code: nil)
            case .blockedReadOnly: entry = ProblemEntry(time: now, kind: "blocked-read-only", code: nil)
            case .io: entry = ProblemEntry(time: now, kind: "file", code: nil)
            case .invalid: entry = ProblemEntry(time: now, kind: "invalid", code: nil)
            }
        } else {
            entry = ProblemEntry(time: now, kind: "other", code: nil)
        }
        lock.lock()
        defer { lock.unlock() }
        if let last = entries.last, last.kind == entry.kind, last.code == entry.code,
           abs(now.timeIntervalSince(last.time)) < 1 { return }
        entries.append(entry)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    /// Oldest first.
    public var recent: [ProblemEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
