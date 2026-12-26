import AppKit
import DataArmCore

extension Notification.Name {
    /// A table tab opened its connection. `object` is the `TableEngine`, userInfo["source"] the connection's source id.
    static let dataArmTableSourceBound = Notification.Name("dataarm.tableSourceBound")
}

/// One line in the Services output: a statement and its result, or a plain note ("Connected").
struct ServicesEntry: Identifiable {
    enum State { case running, done(StatementEvent.Finished), note }
    let id: UUID
    let source: UUID?
    var kind: ConnectionKind
    var database: String?
    var sql: String
    var startedAt: Date
    var finishedAt: Date?
    var isInternal: Bool
    var state: State

    var isError: Bool { if case .done(let f) = state, case .error = f.outcome { return true }; return false }
    var duration: Duration? { if case .done(let f) = state { return f.duration }; return nil }
}

/// A session in the outline: one per open table tab, console or tool (a connection of this window).
struct ServicesSession {
    let source: UUID
    var label: String
    var kind: ConnectionKind
    var alive = true
    var running: Set<UUID> = []
    var runningSince: Date?
    var last: Duration?
}

/// Everything the Services panel shows. Listens to each connected session's statements, keeps the newest
/// 5,000 per connection, and writes table and tool statements to the connection's History.
@MainActor
final class ServicesModel {
    static let entryLimit = 5_000

    final class Log {
        let connection: UUID
        var name: String
        var entries: [ServicesEntry] = []
        var sessions: [UUID: ServicesSession] = [:]
        var order: [UUID] = []
        var unreadError = false
        var task: Task<Void, Never>?
        init(connection: UUID, name: String) { self.connection = connection; self.name = name }
    }

    private(set) var logs: [UUID: Log] = [:]
    private(set) var connectionOrder: [UUID] = []
    /// Set whenever anything changed; the panel and the tab bar redraw from it.
    var onChange: (() -> Void)?
    /// Sources with a statement running: for the tab spinner and the top bar.
    var onBusyChange: (() -> Void)?
    private var lastHistorySQL: [UUID: String] = [:]
    private var pending = false

    var busySources: Set<UUID> {
        var s = Set<UUID>()
        for l in logs.values { for (k, v) in l.sessions where !v.running.isEmpty { s.insert(k) } }
        return s
    }
    /// When the oldest running statement of this session started; nil when idle.
    func runningSince(source: UUID) -> Date? {
        for l in logs.values { if let d = l.sessions[source]?.runningSince { return d } }
        return nil
    }
    var hasUnreadError: Bool { logs.values.contains { $0.unreadError } }

    func attach(connection: UUID, name: String, session: Session) {
        detach(connection: connection, note: nil)
        let log = logs[connection] ?? Log(connection: connection, name: name)
        log.name = name
        if logs[connection] == nil { connectionOrder.append(connection) }
        logs[connection] = log
        note(connection, "Connected")
        let stream = session.statementEvents
        log.task = Task { [weak self] in
            for await e in stream { self?.handle(e, connection: connection) }
        }
    }

    func detach(connection: UUID, note text: String? = "Disconnected") {
        guard let log = logs[connection], log.task != nil else { return }
        log.task?.cancel(); log.task = nil
        if let text { note(connection, text) }
    }

    func note(_ connection: UUID, _ text: String) {
        guard let log = logs[connection] else { return }
        append(ServicesEntry(id: UUID(), source: nil, kind: .schema, database: nil, sql: text, startedAt: Date(),
                             finishedAt: nil, isInternal: false, state: .note), to: log)
        changed()
    }

    func markClosed(source: UUID) {
        for l in logs.values where l.sessions[source] != nil { l.sessions[source]?.alive = false }
        changed()
    }

    func clear(connection: UUID, source: UUID?) {
        guard let log = logs[connection] else { return }
        if let source { log.entries.removeAll { $0.source == source } } else { log.entries.removeAll() }
        log.unreadError = false
        changed()
    }

    func markRead(connection: UUID) { logs[connection]?.unreadError = false; onChange?() }

    // MARK: Events

    private func handle(_ event: StatementEvent, connection: UUID) {
        guard let log = logs[connection] else { return }
        switch event {
        case .started(let s):
            var session = log.sessions[s.source] ?? ServicesSession(source: s.source, label: s.label, kind: s.kind)
            if log.sessions[s.source] == nil { log.order.append(s.source) }
            session.label = s.label; session.kind = s.kind
            if !s.isInternal {
                session.running.insert(s.id)
                if session.runningSince == nil { session.runningSince = Date() }
            }
            log.sessions[s.source] = session
            append(ServicesEntry(id: s.id, source: s.source, kind: s.kind, database: s.database, sql: s.sql,
                                 startedAt: s.at, finishedAt: nil, isInternal: s.isInternal, state: .running), to: log)
            if !s.isInternal { onBusyChange?() }
        case .finished(let f):
            guard let i = log.entries.lastIndex(where: { $0.id == f.id }) else { return }
            log.entries[i].state = .done(f)
            log.entries[i].finishedAt = Date()
            let e = log.entries[i]
            if let src = e.source, var s = log.sessions[src] {
                s.running.remove(f.id)
                if s.running.isEmpty { s.runningSince = nil }
                if !e.isInternal { s.last = f.duration }
                log.sessions[src] = s
            }
            if !e.isInternal {
                onBusyChange?()
                if e.isError { log.unreadError = true }
                record(e, finished: f, connection: connection, label: log.sessions[e.source ?? UUID()]?.label ?? "")
            }
        }
        changed()
    }

    private func append(_ e: ServicesEntry, to log: Log) {
        log.entries.append(e)
        if log.entries.count > Self.entryLimit + 250 { log.entries.removeFirst(log.entries.count - Self.entryLimit) }
    }

    /// Table and tool statements go to History too (consoles write their own). Repeated page loads of the
    /// same text are kept once, so paging does not flood it.
    private func record(_ e: ServicesEntry, finished f: StatementEvent.Finished, connection: UUID, label: String) {
        guard e.kind == .table || e.kind == .tool || e.kind == .export, let src = e.source else { return }
        if lastHistorySQL[src] == e.sql { return }
        lastHistorySQL[src] = e.sql
        var rows: Int?
        var error: String?
        switch f.outcome {
        case .rows(let n): rows = n
        case .affected: break
        case .cancelled: return
        case .error(let code, let message): error = "[\(code)] \(message)"
        }
        let entry = HistoryEntry(sql: e.sql, executedAt: e.startedAt, duration: Self.seconds(f.duration), rowCount: rows,
                                 errorMessage: error, database: e.database,
                                 executionTime: f.executionTime.map(Self.seconds), fetchTime: f.fetchTime.map(Self.seconds),
                                 source: "\(e.kind.rawValue): \(label)")
        let history = QueryStores.history(for: connection)
        Task.detached {
            try? await history.append(entry)
            await MainActor.run { NotificationCenter.default.post(name: .dataArmQueryHistoryDidChange, object: connection) }
        }
    }

    static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pending = false
            self?.onChange?()
        }
    }
}
