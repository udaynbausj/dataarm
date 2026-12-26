import AppKit
import DataArmCore

/// What the Processes tab shows and does. Reads the server's process list on a connection of its own,
/// never two reads at once, and keeps filters and sorting here so the view stays simple.
@MainActor
final class ProcessListModel {
    /// Grid columns, in order. `app` is the "this app" tag.
    enum Column: Int, CaseIterable {
        case id, app, user, host, database, command, time, state, info

        var title: String {
            switch self {
            case .id: return "Id"
            case .app: return ""
            case .user: return "User"
            case .host: return "Host"
            case .database: return "db"
            case .command: return "Command"
            case .time: return "Time"
            case .state: return "State"
            case .info: return "Info"
            }
        }
        var kind: ColumnKind { self == .id || self == .time ? .integer : .text }
    }

    static let intervals = [2, 5, 10]
    /// Amber from here, red from `redAfter` (seconds).
    static let amberAfter = 10
    /// Made-up rows for screenshot runs. Empty in normal use.
    static var debugRows: [ProcessRow] = []
    static let redAfter = 60

    let context: WorkspaceContext
    var onChange: (() -> Void)?

    private(set) var snapshot: ProcessSnapshot?
    private(set) var visible: [ProcessRow] = []
    private(set) var isRefreshing = false
    private(set) var lastUpdated: Date?
    private(set) var errorMessage: String?
    private(set) var isKilling = false

    var hideSleeping = true { didSet { rebuild() } }
    var onlyMyUser = false { didSet { rebuild() } }
    var search = "" { didSet { rebuild() } }
    private(set) var sortColumn = Column.time
    private(set) var sortAscending = false

    var autoRefresh: Bool { didSet { if autoRefresh { refreshIfDue() } ; onChange?() } }
    var interval = 5 { didSet { onChange?() } }
    /// False while another tab is shown or the window is covered.
    var isActive = false {
        didSet {
            guard isActive && !oldValue else { return }
            // The first look happens even when auto-refresh is off (production default).
            if snapshot == nil { refresh() } else { refreshIfDue() }
        }
    }

    private var connection: QueryConnection?
    private var loop: Task<Void, Never>?
    private var lastStart: ContinuousClock.Instant?
    private var closed = false

    var isReadOnly: Bool { context.profile.readOnly }

    init(context: WorkspaceContext) {
        self.context = context
        autoRefresh = context.profile.environment != .production
    }

    // MARK: Reading

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshIfDue()
                try? await Task.sleep(for: .milliseconds(self.autoRefresh ? 250 : 1000))
            }
        }
    }

    /// Reads once now. A call while a read is running does nothing.
    func refresh() {
        guard !isRefreshing, !closed else { return }
        isRefreshing = true
        lastStart = .now
        onChange?()
        let session = context.session
        Task {
            do {
                let conn = try await openConnection()
                let snap = try await ProcessList.fetch(on: conn, session: session)
                guard !closed else { return }
                snapshot = snap
                lastUpdated = snap.fetchedAt
                errorMessage = nil
                rebuild(notify: false)
            } catch {
                guard !closed else { return }
                errorMessage = error.dataArmMessage
            }
            isRefreshing = false
            onChange?()
        }
    }

    private func refreshIfDue() {
        guard isActive, autoRefresh, !isRefreshing, !isKilling, !closed else { return }
        if let lastStart, ContinuousClock.now - lastStart < .seconds(interval) { return }
        refresh()
    }

    private func openConnection() async throws -> QueryConnection {
        if let connection { return connection }
        let c = try await context.session.makeQueryConnection()
        if closed { await c.close(); throw DataArmError.cancelled }
        connection = c
        return c
    }

    func close() async {
        closed = true
        loop?.cancel()
        loop = nil
        let c = connection
        connection = nil
        if let c {
            let id = await c.connectionID
            await c.close()
            await OwnConnections.shared.remove(id)
        }
    }

    // MARK: Filters and sorting

    func setSort(_ column: Column) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            // Time is most useful longest first; text reads best A to Z.
            sortAscending = !(column == .time)
        }
        rebuild()
    }

    private func rebuild(notify: Bool = true) {
        let me = context.profile.user
        let needle = search.trimmingCharacters(in: .whitespaces)
        var rows = (snapshot?.rows ?? []) + Self.debugRows
        if hideSleeping { rows.removeAll { $0.isSleeping } }
        if onlyMyUser { rows.removeAll { $0.user != me } }
        if !needle.isEmpty {
            rows.removeAll { r in
                ![r.user, r.host, r.database ?? "", r.info ?? ""].contains { $0.range(of: needle, options: .caseInsensitive) != nil }
            }
        }
        let asc = sortAscending
        let col = sortColumn
        let own = snapshot?.ownIDs ?? []
        func text(_ r: ProcessRow) -> String {
            switch col {
            case .user: return r.user
            case .host: return r.host
            case .database: return r.database ?? ""
            case .command: return r.command
            case .state: return r.state ?? ""
            case .info: return r.info ?? ""
            default: return ""
            }
        }
        rows.sort { a, b in
            var result: ComparisonResult
            switch col {
            case .id: result = a.id == b.id ? .orderedSame : (a.id < b.id ? .orderedAscending : .orderedDescending)
            case .time: result = a.seconds == b.seconds ? .orderedSame : (a.seconds < b.seconds ? .orderedAscending : .orderedDescending)
            case .app:
                let x = own.contains(a.id), y = own.contains(b.id)
                result = x == y ? .orderedSame : (x ? .orderedDescending : .orderedAscending)
            default: result = text(a).localizedCaseInsensitiveCompare(text(b))
            }
            if result == .orderedSame { return a.id < b.id }
            return asc ? result == .orderedAscending : result == .orderedDescending
        }
        visible = rows
        if notify { onChange?() }
    }

    func isOwn(_ id: UInt64) -> Bool { snapshot?.ownIDs.contains(id) ?? false }
    var readerID: UInt64? { snapshot?.readerID }

    // MARK: Cells

    func cell(row: Int, column: Column) -> CellValue {
        guard visible.indices.contains(row) else { return .null }
        let r = visible[row]
        switch column {
        case .id: return .text(String(r.id))
        case .app: return .text("")
        case .user: return .text(r.user)
        case .host: return .text(r.host)
        case .database: return r.database.map { .text($0) } ?? .null
        case .command: return .text(r.command)
        case .time: return .text(ProcessList.humanDuration(seconds: r.seconds))
        case .state: return r.state.map { .text($0) } ?? .null
        case .info:
            guard let info = r.info, !info.isEmpty else { return .null }
            return .text(Self.oneLine(info))
        }
    }

    /// Whitespace runs (including line breaks) become one space.
    static func oneLine(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(min(s.count, 400))
        var lastSpace = true
        for ch in s.prefix(400) {
            if ch.isWhitespace {
                if !lastSpace { out.append(" ") }
                lastSpace = true
            } else {
                out.append(ch)
                lastSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Kill

    /// Why killing is not possible right now, or nil.
    var killBlockedReason: String? {
        isReadOnly ? "This connection is read-only" : nil
    }

    /// Rows the user may kill: never this tab's own reading connection.
    func killable(_ rows: [ProcessRow]) -> [ProcessRow] {
        rows.filter { $0.id != readerID }
    }

    func kill(_ rows: [ProcessRow], mode: ProcessKillMode) async -> [ProcessKillResult] {
        guard killBlockedReason == nil else { return [] }
        isKilling = true
        onChange?()
        var results: [ProcessKillResult]
        do {
            let conn = try await openConnection()
            let protect: Set<UInt64> = readerID.map { [$0] } ?? []
            results = try await ProcessList.kill(ids: rows.map(\.id), mode: mode, on: conn, readOnly: isReadOnly, protecting: protect,
                                                askedBy: .person)
        } catch {
            let message = error.dataArmMessage
            results = rows.map { ProcessKillResult(id: $0.id, mode: mode, error: message) }
        }
        isKilling = false
        // A read that was already running started before the kill; wait for it, then read again.
        while isRefreshing { try? await Task.sleep(for: .milliseconds(50)) }
        refresh()
        return results
    }
}
