import Foundation
import DataArmCore

/// Everything a table tab does with the database, without any views: load a page, count rows, sort,
/// filter, keep pending edits, apply them. The tab draws what this reports.
///
/// One connection per tab, and a connection runs one statement at a time. So a page load and a row count
/// never overlap: a new load first cancels the count and waits for it to stop.
@MainActor
final class TableEngine {
    enum LoadState: Equatable {
        case idle
        case loading
        case failed(String)
    }

    enum Change {
        case loadState
        /// A page arrived. `preserveView` keeps scroll position and selection (refresh, after apply).
        case page(preserveView: Bool)
        case paging
        case structure
        case edits
        /// A load was cancelled, so sort, filter and page went back to what is on screen.
        case reverted
    }

    struct Page {
        var columns: [ResultColumn]
        var rows: [Row]
        var duration: Duration
    }

    let table: TableSummary
    let session: Session
    private let startingReadOnly: Bool
    /// Asked every time, so read-only switched on while the tab is open takes effect at once.
    var readOnlyNow: (() -> Bool)?
    /// The saved settings allow writes but the open connection has not reconnected yet.
    var writeAfterReconnect: (() -> Bool)?
    /// The open connection is read-only.
    var connectionIsReadOnly: Bool { readOnlyNow?() ?? startingReadOnly }

    var onChange: ((Change) -> Void)?

    private(set) var paging = TablePaging()
    /// Filters in force. The filter bar keeps its own draft until the person applies it.
    private(set) var filters = FilterState()
    private(set) var sorts = SortCycle()
    private(set) var page: Page?
    private(set) var structure: TableStructure?
    private(set) var structureError: String?
    private(set) var loadState: LoadState = .idle
    private(set) var edits: PendingEdits?
    /// The query whose page is on screen.
    private(set) var shownQuery: TableQuery?

    private var connection: QueryConnection?
    private var loadTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    /// The popover's top-values query. A page load stops it first: one statement per connection.
    private var topValuesTask: Task<[GridTopValue]?, Never>?
    private var generation = 0
    private var estimate: UInt64?
    private var exactCache: (sql: String, count: UInt64)?
    private var abandonedCountSQL: String?

    private struct Committed {
        var filters: FilterState
        var sorts: SortCycle
        var page: Int
        var pageSize: Int
    }
    private var committed: Committed?

    init(table: TableSummary, session: Session, connectionIsReadOnly: Bool) {
        self.table = table
        self.session = session
        self.startingReadOnly = connectionIsReadOnly
        estimate = table.estimatedRows
    }

    // MARK: Asking questions

    var kinds: [String: ColumnKind] {
        var out: [String: ColumnKind] = [:]
        for c in page?.columns ?? [] { out[c.name] = c.kind }
        for c in structure?.columns ?? [] { out[c.name] = c.kind }
        return out
    }

    /// Column names for the filter bar, in table order.
    var columnNames: [String] {
        if let s = structure { return s.columns.sorted { $0.position < $1.position }.map(\.name) }
        return page?.columns.map(\.name) ?? []
    }

    var isLoading: Bool { loadState == .loading }

    /// `--slow-load <ms>`: every page load waits this long first, so the loading states can be captured.
    /// `--slow-load-first-only` limits it to the first open.
    static let debugLoadDelay: Int? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--slow-load"), i + 1 < a.count else { return nil }
        return Int(a[i + 1])
    }()
    static let debugDelayFirstOnly = CommandLine.arguments.contains("--slow-load-first-only")
    var isCounting: Bool { if case .counting = paging.total { return true } else { return false } }
    var hasChanges: Bool { edits?.hasChanges ?? false }

    /// True when rows may be changed here at all.
    var canEdit: Bool { !connectionIsReadOnly && edits?.canEdit == true }

    /// Short reason for the pager menu and the status bar, or `nil` when editable (or not known yet).
    var readOnlyReason: String? {
        if connectionIsReadOnly { return writeAfterReconnect?() == true ? "Read-only until reconnect" : "Read-only connection" }
        guard page != nil else { return nil }
        if table.kind == .view || structure?.table.kind == .view { return "View — read-only" }
        guard let structure else { return "Could not read the table structure — read-only" }
        if structure.primaryKey.isEmpty { return "No primary key — read-only" }
        return edits?.readOnlyReason == nil ? nil : "Read-only"
    }

    /// The long wording from `PendingEdits`, for a tooltip.
    var readOnlyDetail: String? {
        if connectionIsReadOnly {
            return writeAfterReconnect?() == true ? ReadOnlyWording.reconnectForWrite : "This connection is read-only. Nothing can be changed."
        }
        if page != nil, structure == nil, let structureError { return structureError }
        return edits?.readOnlyReason
    }

    func makeQuery() -> TableQuery {
        var q = TableQuery(database: table.database, table: table.name, filters: [], rawWhere: nil,
                           sorts: sorts.sorts, limit: paging.pageSize, offset: paging.offset)
        filters.apply(to: &q, kinds: kinds, columnNames: columnNames)
        return q
    }

    // MARK: Changing what is shown (the caller has already dealt with pending edits)

    func setFilters(_ new: FilterState) {
        filters = new
        paging.page = 0
        load()
    }

    func clickSort(column: String, additive: Bool) {
        sorts.click(column, additive: additive)
        paging.page = 0
        load()
    }

    /// Sort from the column popover. `ascending` nil stops sorting on `column`.
    func setSort(column: String, ascending: Bool?, additive: Bool) {
        sorts.set(column, ascending: ascending, additive: additive)
        paging.page = 0
        load()
    }

    /// Sort from the ORDER BY field: replaces every sort.
    func setSorts(_ list: [TableSort]) {
        sorts = SortCycle(sorts: list)
        paging.page = 0
        load()
    }

    // MARK: Top values

    /// Above this many rows (the server's estimate) a GROUP BY for the popover would be too slow to wait for.
    static let topValuesRowLimit: UInt64 = 2_000_000

    /// Whether the popover may ask for the top values of a column of this kind at all.
    static func topValuesMakeSense(for kind: ColumnKind) -> Bool {
        switch kind {
        case .binary, .json, .geometry: return false
        default: return true
        }
    }

    /// The SQL for the most frequent values of `column`, with every other filter (and the search) in force.
    /// `others` is the filter without this column's own condition, when the caller knows it better
    /// (a condition written into the WHERE text); else the builder rows on the column are left out.
    func topValuesSQL(column: String, limit: Int = 12, others given: FilterState? = nil) -> String {
        var others = given ?? filters
        if given == nil { others.rows.removeAll { $0.column == column } }
        var q = TableQuery(database: table.database, table: table.name, limit: nil)
        others.apply(to: &q, kinds: kinds, columnNames: columnNames)
        let col = SQLQuote.identifier(column)
        var sql = "SELECT \(col), COUNT(*) AS `count` FROM \(SQLQuote.qualified(database: table.database, table: table.name))"
        if let w = q.whereClause { sql += "\nWHERE " + w }
        sql += "\nGROUP BY \(col)\nORDER BY `count` DESC, \(col)\nLIMIT \(limit)"
        return sql
    }

    /// The most frequent values of `column`, or nil when it would be too slow or makes no sense.
    /// Waits for a running page load or count (one statement at a time per connection). Cancelling the
    /// calling task stops the query on the server.
    func topValues(column: String, others: FilterState? = nil) async -> [GridTopValue]? {
        guard Self.topValuesMakeSense(for: kinds[column] ?? .other) else { return nil }
        if let estimate, estimate > Self.topValuesRowLimit { return nil }
        let sql = topValuesSQL(column: column, others: others)
        let waitLoad = loadTask, waitCount = countTask, waitTop = topValuesTask
        waitTop?.cancel()
        let task = Task { [weak self] () -> [GridTopValue]? in
            await waitLoad?.value
            await waitCount?.value
            await waitTop?.value
            guard let self, !Task.isCancelled else { return nil }
            do {
                let result = try await self.ensureConnection().run(sql)
                return result.rows.compactMap { row in
                    guard row.count >= 2, case .text(let n) = row[1], let count = Int(n) else { return nil }
                    return GridTopValue(value: row[0], count: count)
                }
            } catch {
                return nil
            }
        }
        topValuesTask = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func goToPage(_ index: Int) {
        paging.page = max(0, index)
        load()
    }

    func goToLastPage() async {
        if let last = paging.lastPage { return goToPage(last) }
        // The last page needs the exact total.
        startCount()
        await countTask?.value
        if let last = paging.lastPage { goToPage(last) }
    }

    func setPageSize(_ size: Int) {
        guard size != paging.pageSize else { return }
        // Keep the first row of the page on screen.
        let first = paging.offset
        paging.pageSize = size
        paging.page = first / size
        load()
    }

    /// Reloads the current page and the structure. Counts are forgotten, since rows may have come or gone.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        exactCache = nil
        abandonedCountSQL = nil
        return load(preserveView: true, reloadStructure: true)
    }

    // MARK: Loading

    @discardableResult
    func load(preserveView: Bool = false, reloadStructure: Bool = false) -> Task<Void, Never> {
        generation += 1
        let gen = generation
        let previousLoad = loadTask
        let previousCount = countTask
        let previousTop = topValuesTask
        previousLoad?.cancel()
        previousCount?.cancel()
        previousTop?.cancel()
        if isCounting {
            // Paging while a count runs stops it, and it is not started again by the next page.
            abandonedCountSQL = shownQuery?.countSQL()
            paging.total = baseTotal()
            onChange?(.paging)
        }
        loadState = .loading
        onChange?(.loadState)
        let query = makeQuery()
        let needStructure = structure == nil || reloadStructure
        let task = Task { [weak self] in
            await previousLoad?.value
            await previousTop?.value
            await previousCount?.value
            guard let self, gen == self.generation else { return }
            await self.runLoad(query, gen: gen, preserveView: preserveView, needStructure: needStructure)
        }
        loadTask = task
        return task
    }

    private func runLoad(_ query: TableQuery, gen: Int, preserveView: Bool, needStructure: Bool) async {
        var structureTask: Task<TableStructure, Error>?
        do {
            let conn = try await ensureConnection()
            if needStructure {
                let session = self.session, database = table.database, name = table.name
                structureTask = Task { try await session.schema.structure(database: database, table: name) }
            }
            if let ms = Self.debugLoadDelay, page == nil || !Self.debugDelayFirstOnly { try? await Task.sleep(for: .milliseconds(ms)) }
            let result = try await conn.run(query.selectSQL())
            guard gen == generation else { return }
            if let structureTask {
                do {
                    structure = try await structureTask.value
                    structureError = nil
                    if estimate == nil { estimate = structure?.table.estimatedRows }
                } catch {
                    structure = nil
                    structureError = "Could not read the table structure: \(error.dataArmMessage)"
                }
                guard gen == generation else { return }
                onChange?(.structure)
            }
            if result.rows.isEmpty, paging.page > 0 {
                // The data got shorter than the page we asked for. Remember where it ends and go back one page.
                exactCache = (query.countSQL(), UInt64(paging.offset))
                paging.page -= 1
                load()
                return
            }
            page = Page(columns: result.columns, rows: result.rows, duration: result.duration)
            shownQuery = query
            committed = Committed(filters: filters, sorts: sorts, page: paging.page, pageSize: paging.pageSize)
            paging.rowsOnPage = result.rows.count
            edits = structure.map { PendingEdits(structure: $0, rows: result.rows, columnNames: result.columns.map(\.name)) }
            loadState = .idle
            updateTotal(for: query)
            // Before the notifications, so the pager never flashes a guess while a count is about to start.
            startCountIfWanted(for: query)
            onChange?(.page(preserveView: preserveView))
            onChange?(.loadState)
            onChange?(.paging)
            onChange?(.edits)
        } catch {
            guard gen == generation else { return }
            if let dataarm = error as? DataArmError, case .cancelled = dataarm {
                revert()
                loadState = .idle
            } else {
                if let dataarm = error as? DataArmError, case .connectionLost = dataarm { await dropConnection() }
                loadState = .failed(error.dataArmMessage)
            }
            onChange?(.loadState)
        }
    }

    /// ⌘.: stops a running page load (the old page stays on screen) or a running count.
    func cancel() {
        if loadState == .loading {
            generation += 1
            loadTask?.cancel()
            countTask?.cancel()
            revert()
            loadState = .idle
            onChange?(.loadState)
        } else if isCounting {
            cancelCount()
        }
    }

    private func revert() {
        guard let c = committed else { return }
        filters = c.filters
        sorts = c.sorts
        paging.page = c.page
        paging.pageSize = c.pageSize
        if isCounting { paging.total = baseTotal() }
        onChange?(.reverted)
        onChange?(.paging)
    }

    // MARK: Counting

    private func baseTotal() -> TablePaging.Total {
        if filters.isActive { return .unknown }
        return estimate.map { .estimate($0) } ?? .unknown
    }

    private func updateTotal(for query: TableQuery) {
        let n = paging.rowsOnPage
        let sql = query.countSQL()
        if n < paging.pageSize, n > 0 || paging.page == 0 {
            // A short page tells us the end, so the total is known without counting.
            exactCache = (sql, UInt64(paging.offset + n))
        }
        if let c = exactCache, c.sql == sql {
            paging.total = .exact(c.count)
        } else {
            paging.total = baseTotal()
        }
    }

    private func startCountIfWanted(for query: TableQuery) {
        guard paging.exactTotal == nil else { return }
        let sql = query.countSQL()
        guard sql != abandonedCountSQL, filters.isActive || estimate == nil else { return }
        startCount()
    }

    /// Runs `COUNT(*)` after the page, on the same connection. Click on the total, or automatic with a filter.
    func startCount() {
        guard !isCounting, paging.exactTotal == nil, let query = shownQuery else { return }
        let sql = query.countSQL()
        abandonedCountSQL = nil
        paging.total = .counting(estimate: filters.isActive ? nil : estimate)
        onChange?(.paging)
        let gen = generation
        let waitFor = loadTask
        let waitTop = topValuesTask
        countTask = Task { [weak self] in
            await waitFor?.value
            await waitTop?.value
            guard let self, gen == self.generation else { return }
            do {
                let conn = try await self.ensureConnection()
                let result = try await conn.run(sql)
                guard gen == self.generation, self.isCounting else { return }
                if let row = result.rows.first, case .text(let text)? = row.first, let n = UInt64(text) {
                    self.exactCache = (sql, n)
                    self.paging.total = .exact(n)
                } else {
                    self.paging.total = self.baseTotal()
                }
                self.onChange?(.paging)
            } catch {
                guard gen == self.generation, self.isCounting else { return }
                self.abandonedCountSQL = sql
                self.paging.total = self.baseTotal()
                self.onChange?(.paging)
            }
        }
    }

    private func cancelCount() {
        abandonedCountSQL = shownQuery?.countSQL()
        countTask?.cancel()
        paging.total = baseTotal()
        onChange?(.paging)
    }

    // MARK: Edits

    func mutateEdits(_ body: (inout PendingEdits) -> Void) {
        guard var e = edits else { return }
        body(&e)
        edits = e
        onChange?(.edits)
    }

    /// Writes all pending edits in one transaction, then reloads the page keeping the view.
    func applyEdits() async throws -> EditRunner.Summary {
        guard let pending = edits, pending.hasChanges else { return EditRunner.Summary() }
        // Pending edits made before read-only was switched on must not go out.
        if connectionIsReadOnly {
            throw EditRunner.Failure(statement: nil, message: writeAfterReconnect?() == true ? ReadOnlyWording.reconnectForWrite
                                                                                               : "This connection is read-only. Nothing was changed.")
        }
        // A running count holds the connection; stop it and wait.
        if isCounting { cancelCount() }
        topValuesTask?.cancel()
        await countTask?.value
        await loadTask?.value
        await topValuesTask?.value
        let conn: QueryConnection
        do { conn = try await ensureConnection() } catch {
            throw EditRunner.Failure(statement: nil, message: error.dataArmMessage)
        }
        let summary = try await EditRunner.run(pending.statements(), on: conn, askedBy: .person)
        exactCache = nil
        await load(preserveView: true).value
        if case .failed = loadState { mutateEdits { $0.discardAll() } }
        return summary
    }

    // MARK: Connection

    private func ensureConnection() async throws -> QueryConnection {
        if let connection { return connection }
        let made = try await session.makeQueryConnection(database: table.database, label: table.name, kind: .table)
        connection = made
        NotificationCenter.default.post(name: .dataArmTableSourceBound, object: self,
                                        userInfo: ["source": made.identity.source])
        return made
    }

    private func dropConnection() async {
        let old = connection
        connection = nil
        await old?.close()
    }

    /// The session was reopened. The old connection is dead; the next statement opens a new one.
    func sessionReconnected() async {
        await dropConnection()
    }

    func close() async {
        generation += 1
        loadTask?.cancel()
        countTask?.cancel()
        await loadTask?.value
        await countTask?.value
        await dropConnection()
    }

    /// Runs a statement on this tab's connection. For tests and for debug flags.
    func runForTest(_ sql: String) async throws -> StatementResult {
        try await ensureConnection().run(sql, askedBy: .person)
    }

    var currentConnection: QueryConnection? { connection }

    func countTaskForTest() async { await countTask?.value }
}
