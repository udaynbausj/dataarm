import Foundation
import DataArmCore

/// What ⌘↩ / ⇧⌘↩ asked to run.
enum QueryScope: Equatable {
    case current
    case selection
    case all
}

/// Picking the statements to send. Ranges are always in the editor's text.
enum QueryScript {
    /// The selected text split into statements, with ranges moved to where the selection starts.
    static func statements(inSelection text: String, at offset: Int) -> [SQLStatement] {
        StatementSplitter.split(text).map {
            SQLStatement(text: $0.text, range: NSRange(location: $0.range.location + offset, length: $0.range.length),
                         endOffset: $0.endOffset + offset)
        }
    }

    /// First word in capitals, looking past comments and opening brackets.
    static func firstWord(_ sql: String) -> String {
        let units = Array(sql.utf16)
        for t in SQLTokenizer.tokenize(utf16: units) {
            switch t.kind {
            case .comment: continue
            case .punctuation where t.range.length == 1 && units[t.range.location] == 0x28: continue
            case .keyword, .identifier, .function:
                return String(decoding: units[t.range.location..<t.range.upperBound], as: UTF16.self).uppercased()
            default: return ""
            }
        }
        return ""
    }

    /// Statements MySQL commits on its own, ending any open transaction first (DDL and a few others).
    static func commitsImplicitly(_ sql: String) -> Bool { TransactionTracker.commitsImplicitly(sql) }

    /// CREATE, ALTER, DROP, RENAME: the sidebar and autocomplete must read the schema again afterwards.
    static func changesSchema(_ sql: String) -> Bool {
        if StatementCheck.risk(sql) == .changesSchema { return true }
        return ["CREATE", "ALTER", "DROP", "RENAME"].contains(firstWord(sql))
    }
}

/// A statement the user must confirm before it is sent.
struct RiskyStatement: Equatable {
    var number: Int
    var statement: SQLStatement
    var risk: StatementRisk
    /// "Deletes every row in orders (about 300K rows)."
    var effect: String
}

/// The checks that run before anything is sent.
enum QuerySafety {
    enum Verdict: Equatable {
        case allowed
        /// Read-only connection and these statements (0-based) could change something. Nothing is sent.
        case blocked([Int])
        case confirm([RiskyStatement])
    }

    /// `rowEstimate` gives the table's row estimate for the effect line, when known.
    static func evaluate(_ statements: [SQLStatement], profile: ConnectionProfile,
                         rowEstimate: (_ database: String?, _ table: String) -> UInt64? = { _, _ in nil }) -> Verdict {
        if profile.readOnly {
            let bad = statements.indices.filter { !StatementCheck.isReadOnly(statements[$0].text) }
            return bad.isEmpty ? .allowed : .blocked(bad)
        }
        var risky: [RiskyStatement] = []
        for (i, st) in statements.enumerated() {
            let risk = StatementCheck.risk(st.text)
            let ask = risk == .unboundedWrite || (profile.environment == .production && risk > .none)
            if ask {
                risky.append(RiskyStatement(number: i + 1, statement: st, risk: risk,
                                            effect: effect(of: st.text, risk: risk, rowEstimate: rowEstimate)))
            }
        }
        return risky.isEmpty ? .allowed : .confirm(risky)
    }

    /// The table (and database) a write names, e.g. `DELETE FROM shop.orders` gives ("shop", "orders").
    static func target(of sql: String) -> (verb: String, kind: String, database: String?, name: String)? {
        let units = Array(sql.utf16)
        let toks = SQLTokenizer.tokenize(utf16: units).filter { $0.kind != .comment }
        func text(_ i: Int) -> String {
            guard i < toks.count else { return "" }
            return String(decoding: units[toks[i].range.location..<toks[i].range.upperBound], as: UTF16.self)
        }
        func up(_ i: Int) -> String { text(i).uppercased() }
        func isName(_ i: Int) -> Bool {
            i < toks.count && [.identifier, .quotedIdentifier, .keyword].contains(toks[i].kind)
        }
        func name(at i: Int) -> (String?, String)? {
            guard isName(i) else { return nil }
            func clean(_ s: String) -> String {
                var t = s
                if t.hasPrefix("`"), t.hasSuffix("`"), t.count >= 2 { t = String(t.dropFirst().dropLast()) }
                return t.replacingOccurrences(of: "``", with: "`")
            }
            if text(i + 1) == ".", isName(i + 2) { return (clean(text(i)), clean(text(i + 2))) }
            return (nil, clean(text(i)))
        }
        guard !toks.isEmpty else { return nil }
        let verb = up(0)
        var i = 1
        let skip: Set<String> = ["LOW_PRIORITY", "QUICK", "IGNORE", "TEMPORARY", "IF", "NOT", "EXISTS", "OR", "REPLACE",
                                 "DELAYED", "HIGH_PRIORITY", "ONLINE", "OFFLINE"]
        var kind = "table"
        switch verb {
        case "DELETE":
            guard let f = toks.indices.first(where: { up($0) == "FROM" }) else { return nil }
            i = f + 1
        case "UPDATE":
            while skip.contains(up(i)) { i += 1 }
        case "INSERT", "REPLACE":
            while skip.contains(up(i)) { i += 1 }
            if up(i) == "INTO" { i += 1 }
        case "TRUNCATE":
            if up(i) == "TABLE" { i += 1 }
        case "DROP", "CREATE", "ALTER", "RENAME":
            while skip.contains(up(i)) || ["DEFINER", "ALGORITHM", "SQL", "SECURITY", "UNIQUE", "FULLTEXT", "SPATIAL"].contains(up(i)) { i += 1 }
            let k = up(i)
            switch k {
            case "TABLE", "TABLES": kind = "table"
            case "DATABASE", "SCHEMA": kind = "database"
            case "VIEW": kind = "view"
            case "INDEX":
                kind = "index"
                // DROP INDEX x ON t: the table is what matters.
                if let on = toks.indices.first(where: { up($0) == "ON" }), let n = name(at: on + 1) {
                    return (verb, "index", n.0, n.1)
                }
            case "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "USER", "ROLE": kind = k.lowercased()
            default: return nil
            }
            i += 1
            while skip.contains(up(i)) { i += 1 }
        default:
            return nil
        }
        guard let n = name(at: i) else { return nil }
        return (verb, kind, n.0, n.1)
    }

    static func effect(of sql: String, risk: StatementRisk,
                       rowEstimate: (_ database: String?, _ table: String) -> UInt64?) -> String {
        guard let t = target(of: sql) else {
            switch risk {
            case .unboundedWrite: return "Changes or removes data without a WHERE clause."
            case .changesSchema: return "Changes the database structure."
            default: return "Changes data."
            }
        }
        let shown = t.database.map { "\($0).\(t.name)" } ?? t.name
        let rows = rowEstimate(t.database, t.name).flatMap { ShellTheme.estimatedRows($0) }
        let about = rows.map { " (\($0) rows)" } ?? ""
        switch (t.verb, risk) {
        case ("DELETE", .unboundedWrite): return "Deletes every row in \(shown)\(about)."
        case ("UPDATE", .unboundedWrite): return "Changes every row in \(shown)\(about)."
        case ("TRUNCATE", _): return "Removes every row in \(shown)\(about)."
        case ("DROP", _):
            switch t.kind {
            case "database": return "Drops the database \(shown) and everything in it."
            case "table": return "Drops the table \(shown) and all its rows\(about)."
            case "index": return "Drops an index on \(shown)."
            default: return "Drops the \(t.kind) \(shown)."
            }
        case ("CREATE", _): return "Creates the \(t.kind) \(shown)."
        case ("ALTER", _): return "Changes the structure of \(shown)\(about)."
        case ("RENAME", _): return "Renames \(shown)."
        case ("INSERT", _), ("REPLACE", _): return "Adds rows to \(shown)."
        case ("DELETE", _): return "Deletes rows from \(shown)."
        case ("UPDATE", _): return "Changes rows in \(shown)."
        default: return "Changes \(shown)."
        }
    }
}

/// The words of the quiet lines that go with a result.
enum ResultNotes {
    static func frozenReads(since: Date) -> String {
        "Inside an open transaction: reads show the data as it was at \(clock(since)). Commit or roll back to see newer rows."
    }

    static let reconnected = "The server had closed this console's idle connection, so DataArm reconnected. "
        + "Session settings (SET variables, temporary tables, locks) start fresh."

    /// HH:mm:ss in the Mac's time zone.
    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}

/// The outcome of one statement of a run.
struct QueryResultItem {
    enum Outcome {
        case rows(StatementResult)
        case done(StatementResult)
        case failed(DataArmError)
        case cancelled(after: Duration)
    }

    /// 1-based position in the run, and how many statements the run had.
    var number: Int
    var total: Int
    var statement: SQLStatement
    var outcome: Outcome
    var database: String?
    /// When the statement was sent (local time).
    var startedAt = Date()
    /// The server's id of the tab's connection when it ran.
    var connectionID: UInt64?
    /// What the server said with `SHOW WARNINGS` right after the statement.
    var warnings: [ServerWarningRow] = []
    /// Shown instead of the table name, e.g. "Plan" for EXPLAIN.
    var title: String?
    /// From the result arriving on the main thread to it being on screen.
    var clientTime: Duration?
    /// Manual mode: this statement committed an open transaction on its own (DDL).
    var committedImplicitly = false
    /// Quiet lines shown with this result: reads inside an open transaction, a reopened connection.
    var notes: [String] = []

    var result: StatementResult? {
        switch outcome {
        case .rows(let r), .done(let r): return r
        default: return nil
        }
    }

    var isError: Bool { if case .failed = outcome { return true } else { return false } }
}

/// What a whole run did.
struct QueryRunReport {
    var total = 0
    var items: [QueryResultItem] = []
    /// 0-based index of the statement that failed.
    var failedAt: Int?
    var cancelled = false
    /// Set when nothing was sent because the connection is read-only (0-based indices of the offenders).
    var blocked: [Int] = []
    /// The tab's connection could not be opened; nothing was sent.
    var connectError: DataArmError?
    var changedSchema = false
    /// A `USE` moved the tab to another database.
    var newDatabase: String?
    var elapsed: Duration = .zero

    var sentCount: Int { items.count }

    /// "statement 3 of 7 failed; 4–7 not run"
    var failureLine: String? {
        guard let f = failedAt, total > 1 else { return nil }
        let n = f + 1
        if n == total { return "Statement \(n) of \(total) failed." }
        let rest = n + 1 == total ? "\(total)" : "\(n + 1)–\(total)"
        return "Statement \(n) of \(total) failed; \(rest) not run."
    }
}

/// Sends statements on the tab's own connection, one at a time, in order, and logs each one sent to history.
/// Plain logic: no views. The tab and the self-test both drive it.
///
/// Transactions: in Manual mode the connection runs with `autocommit = 0`. `transactionOpen` is set after any
/// statement until COMMIT or ROLLBACK; `hasChanges` only after a statement that can change data. A plain read
/// with nothing pending and no transaction the person opened is followed by a quiet COMMIT (see
/// `TransactionTracker`), so the next read is not stuck on the first read's snapshot.
@MainActor
final class QueryRunner {
    static var rowLimit: Int { QuerySettings.rowLimit }

    let session: Session
    private let startingProfile: ConnectionProfile
    /// Asked on every run, so a read-only switch made while connected is seen at once.
    var currentProfile: (() -> ConnectionProfile)?
    var profile: ConnectionProfile { currentProfile?() ?? startingProfile }
    let history: QueryHistory?
    /// The database this tab works in. Follows `USE` and the workspace's switcher.
    var database: String?
    private(set) var connection: QueryConnection?
    private(set) var isRunning = false
    private var cancelRequested = false
    private var closed = false
    private var connectionDatabase: String?
    /// Manual commit (autocommit off) on this console's connection.
    private(set) var manualCommit = false
    private var tracker = TransactionTracker()
    var transactionOpen: Bool { tracker.isOpen }
    var hasChanges: Bool { tracker.hasChanges }
    /// The quiet COMMIT after a plain read, still on its way. The next statement on the connection waits for it.
    private var releasing: Task<Void, Never>?
    /// Whether reads in an open transaction are frozen (REPEATABLE READ or stricter), asked once per connection.
    private var isolationCheckedOn: UInt64?
    private var isolationFrozen = true
    /// The server connection `autocommit = 0` was set on; a quiet reopen gives a new one that needs it again.
    private var autocommitSetOn: UInt64?
    /// Set when the connection went away with a transaction open: the server rolled it back.
    private(set) var lostTransaction = false

    init(session: Session, profile: ConnectionProfile, database: String?, history: QueryHistory?) {
        self.session = session
        self.startingProfile = profile
        self.database = database
        self.history = history
    }

    /// Runs `statements` in order and stops at the first error or at a cancel.
    /// `onResult` gets each outcome as soon as it is known, on the main thread.
    func run(_ statements: [SQLStatement], title: String? = nil, askedBy: AskedBy = .dataarm,
             onResult: (QueryResultItem) -> Void = { _ in }) async -> QueryRunReport {
        var report = QueryRunReport()
        report.total = statements.count
        guard !statements.isEmpty, !isRunning else { return report }

        // The second lock (the first is in the tab): never send a write on a read-only connection.
        if case .blocked(let bad) = QuerySafety.evaluate(statements, profile: profile) {
            report.blocked = bad
            return report
        }

        isRunning = true
        cancelRequested = false
        defer { isRunning = false }
        while sideRunning { try? await Task.sleep(for: .milliseconds(5)) }
        await settleRelease()
        let runStart = ContinuousClock.now

        let conn: QueryConnection
        do {
            conn = try await readyConnection()
        } catch {
            report.elapsed = ContinuousClock.now - runStart
            if cancelRequested || (error as? DataArmError) == .cancelled {
                report.cancelled = true
            } else {
                report.connectError = (error as? DataArmError) ?? .connectionFailed(error.dataArmMessage)
            }
            return report
        }

        for (i, st) in statements.enumerated() {
            if cancelRequested {
                report.cancelled = true
                break
            }
            let started = Date()
            let t0 = ContinuousClock.now
            let db = connectionDatabase
            var item = QueryResultItem(number: i + 1, total: statements.count, statement: st,
                                       outcome: .cancelled(after: .zero), database: db)
            item.startedAt = started
            item.title = title
            item.connectionID = await conn.connectionID
            var entry = HistoryEntry(sql: st.text, executedAt: started, duration: 0, database: db)
            var endQuietly = false
            do {
                await settleRelease()
                try await prepareTransactionMode(conn)
                let r = try await conn.run(st.text, rowLimit: Self.rowLimit, askedBy: askedBy)
                item.connectionID = await conn.connectionID
                item.outcome = r.returnsRows ? .rows(r) : .done(r)
                endQuietly = await noteTransaction(after: st.text, item: &item, on: conn)
                entry.duration = seconds(r.duration)
                if r.returnsRows { entry.rowCount = r.rows.count }
                entry.executionTime = r.executionTime.map(seconds)
                entry.fetchTime = r.fetchTime.map(seconds)
                if QueryScript.changesSchema(st.text) { report.changedSchema = true }
                // Warnings belong to the last statement only, so ask before sending the next one.
                if r.warningCount > 0 { item.warnings = await ServerWarnings.fetch(on: conn) }
            } catch {
                let e = (error as? DataArmError) ?? .invalid(error.dataArmMessage)
                entry.duration = seconds(ContinuousClock.now - t0)
                item.connectionID = await conn.connectionID
                if case .connectionLost = e, transactionOpen || hasChanges {
                    tracker.reset()
                    lostTransaction = true
                }
                if e == .cancelled {
                    item.outcome = .cancelled(after: ContinuousClock.now - runStart)
                    entry.errorMessage = "Cancelled"
                    report.cancelled = true
                } else {
                    item.outcome = .failed(e)
                    entry.errorMessage = e.message
                    report.failedAt = i
                }
            }
            if await conn.takeReopenNotice() { item.notes.append(ResultNotes.reconnected) }
            report.items.append(item)
            await log(entry)
            onResult(item)
            if endQuietly { releaseSnapshot(on: conn) }
            if report.cancelled || report.failedAt != nil { break }
        }

        let now = await conn.currentDatabase
        if now != connectionDatabase {
            connectionDatabase = now
            if let now, now != database { report.newDatabase = now }
            database = now
        }
        report.elapsed = ContinuousClock.now - runStart
        return report
    }

    /// A read on this tab's connection that leaves no result tab, output line or history entry: the classic
    /// EXPLAIN shown beside a plan. Nil when a run is going or the read fails.
    /// A side query is on the connection; the next run waits for it so the two never interleave.
    private var sideRunning = false

    func sideQuery(_ sql: String) async -> StatementResult? {
        guard !isRunning, !sideRunning else { return nil }
        sideRunning = true
        defer { sideRunning = false }
        await settleRelease()
        guard let conn = try? await readyConnection() else { return nil }
        return try? await conn.run(sql, rowLimit: 1_000)
    }

    // MARK: Transactions

    /// Auto or Manual. Switching to Auto with a transaction open is the caller's to ask about first; this
    /// rolls nothing back by itself (MySQL commits when autocommit goes back on, so the caller decides before).
    func setManualCommit(_ manual: Bool) async throws {
        guard manual != manualCommit else { return }
        manualCommit = manual
        guard let c = connection else { return }
        await settleRelease()
        _ = try await c.run(manual ? "SET autocommit = 0" : "SET autocommit = 1")
        autocommitSetOn = manual ? await c.connectionID : nil
        if !manual { tracker.reset() }
    }

    /// The mode a new console starts in, before its connection is opened.
    func preset(manual: Bool) {
        guard connection == nil else { return }
        manualCommit = manual
    }

    /// COMMIT or ROLLBACK on this console's connection.
    func endTransaction(commit: Bool) async throws {
        defer { tracker.reset() }
        guard let c = connection, !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        await settleRelease()
        // Only after the person chose Commit or Rollback (button, or the question when switching to Auto or closing).
        _ = try await c.run(commit ? "COMMIT" : "ROLLBACK", askedBy: .person)
    }

    func clearLostTransaction() { lostTransaction = false }

    private func prepareTransactionMode(_ conn: QueryConnection) async throws {
        guard manualCommit else { return }
        // Reopens a dead connection now, so the id below is the one the statement will run on.
        try await conn.ensureLive()
        let id = await conn.connectionID
        guard autocommitSetOn != id else { return }
        if autocommitSetOn != nil, transactionOpen || hasChanges {
            // The connection was quietly reopened; the old one took its transaction with it.
            tracker.reset()
            lostTransaction = true
        }
        _ = try await conn.run("SET autocommit = 0")
        autocommitSetOn = id
    }

    /// Tells the tracker what ran. True when the transaction should be ended quietly now (the tracker already
    /// says it is closed, so the Commit button and the bar never show it open).
    private func noteTransaction(after sql: String, item: inout QueryResultItem, on conn: QueryConnection) async -> Bool {
        guard manualCommit else { return false }
        let step = tracker.after(sql, ranAt: item.startedAt)
        item.committedImplicitly = step.committedImplicitly
        if QueryScript.firstWord(sql) == "SET", sql.range(of: "isolation", options: .caseInsensitive) != nil {
            isolationCheckedOn = nil
        }
        if let since = step.frozenSince, await conn.inTransaction, await readsAreFrozen(on: conn) {
            item.notes.append(ResultNotes.frozenReads(since: since))
        }
        if step.endQuietly { tracker.reset() }
        return step.endQuietly
    }

    /// READ COMMITTED sees new rows at every read; the note about frozen reads would be wrong there.
    private func readsAreFrozen(on conn: QueryConnection) async -> Bool {
        let id = await conn.connectionID
        if isolationCheckedOn == id { return isolationFrozen }
        var frozen = true
        if let r = try? await conn.run("SELECT @@transaction_isolation"), case .text(let level)? = r.rows.first?.first {
            frozen = !level.uppercased().hasPrefix("READ-")
        }
        isolationCheckedOn = id
        isolationFrozen = frozen
        return frozen
    }

    /// COMMIT after a plain read, off to the side so the result shows at once. The next statement waits for it.
    /// A dead connection needs nothing more: nothing was pending, and the next run reconnects and says so.
    private func releaseSnapshot(on conn: QueryConnection) {
        releasing = Task { try? await conn.endReadSnapshot() }
    }

    private func settleRelease() async {
        guard let task = releasing else { return }
        await task.value
        releasing = nil
    }

    /// Stops the running statement (KILL QUERY on the session's control connection). The connection stays usable.
    func cancel() {
        guard isRunning else { return }
        cancelRequested = true
        let c = connection
        Task { await c?.cancel() }
    }

    /// After a reconnect: the old connection is gone; the next run opens a fresh one.
    func dropConnection() {
        connection = nil
        connectionDatabase = nil
        autocommitSetOn = nil
        if transactionOpen || hasChanges { lostTransaction = true }
        tracker.reset()
    }

    /// The console's schema chooser: `USE` now when the connection is open, else on the next run.
    func use(database name: String) async throws {
        if let c = connection, !isRunning {
            await settleRelease()
            try await c.use(database: name)
            connectionDatabase = name
        }
        database = name
    }

    func close() async {
        closed = true
        if isRunning { cancelRequested = true }
        let c = connection
        connection = nil
        tracker.reset()
        await c?.close()
    }

    private func readyConnection() async throws -> QueryConnection {
        if let c = connection {
            if let db = database, db != connectionDatabase {
                try await c.use(database: db)
                connectionDatabase = db
            }
            return c
        }
        let c = try await session.makeQueryConnection(database: database)
        if cancelRequested || closed {
            await c.close()
            throw DataArmError.cancelled
        }
        connection = c
        connectionDatabase = await c.currentDatabase
        return c
    }

    private func log(_ entry: HistoryEntry) async {
        guard let history else { return }
        try? await history.append(entry)
        NotificationCenter.default.post(name: .dataArmQueryHistoryDidChange, object: profile.id)
    }

    private func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

/// How numbers and times read in the query tab.
enum QueryFormat {
    private static let grouping: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        return f
    }()

    static func count(_ n: Int) -> String { grouping.string(from: NSNumber(value: n)) ?? "\(n)" }
    static func count(_ n: UInt64) -> String { grouping.string(from: NSNumber(value: n)) ?? "\(n)" }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// "42 ms", "2.3 s", "1 min 5 s".
    static func duration(_ d: Duration) -> String { duration(seconds: seconds(d)) }

    static func duration(seconds s: Double) -> String {
        if s < 1 { return "\(max(0, Int((s * 1000).rounded()))) ms" }
        if s < 60 { return String(format: "%.1f s", s) }
        let m = Int(s) / 60
        return "\(m) min \(Int(s) % 60) s"
    }

    static func rows(_ n: Int) -> String { n == 1 ? "1 row" : "\(count(n)) rows" }
}

/// One row of `SHOW WARNINGS`.
struct ServerWarningRow: Hashable, Sendable {
    /// "Note", "Warning" or "Error".
    var level: String
    var code: Int
    var message: String
}

/// Reads the warnings of the statement that just ran on `connection`, before anything else runs there.
enum ServerWarnings {
    static func fetch(on connection: QueryConnection) async -> [ServerWarningRow] {
        guard let list = try? await connection.warnings() else { return [] }
        return list.prefix(200).map { ServerWarningRow(level: $0.level.rawValue, code: $0.code, message: $0.message) }
    }
}
