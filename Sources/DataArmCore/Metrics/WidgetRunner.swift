import Foundation

/// What one widget last got from the server.
public struct WidgetResult: Sendable {
    public var widgetID: UUID
    public var columns: [ResultColumn] = []
    public var rows: [Row] = []
    public var duration: Duration = .zero
    /// The server had more rows than the cap for this kind of widget.
    public var truncated = false
    /// Set when the last run failed. `columns` and `rows` still hold the last good data.
    public var error: String?
    /// When the last run that worked finished.
    public var lastUpdated: Date?
    /// Refresh ticks dropped because the previous run had not finished.
    public var skippedTicks = 0
    public var consecutiveFailures = 0

    /// After this many failures in a row a widget stops refreshing by itself until the user refreshes it.
    public static let failureLimit = 3
    public var autoRefreshStopped: Bool { consecutiveFailures >= Self.failureLimit }
    public var hasRun: Bool { lastUpdated != nil || error != nil }

    public init(widgetID: UUID) { self.widgetID = widgetID }
}

public enum RunnerEvent: Sendable {
    case started(UUID)
    case updated(WidgetResult)
}

/// Runs the widgets of one open board, one at a time, on one connection of its own.
///
/// - A widget never has two runs at once: a tick that finds the last run still waiting or running is dropped
///   and counted in `skippedTicks`.
/// - Each run is stopped after `min(refresh interval, 30 s)`.
/// - Nothing runs while paused. `resume()` refreshes everything once.
/// - After three failures in a row a widget stops refreshing by itself.
public actor WidgetRunner {
    /// Knobs for tests. The real values are the defaults.
    struct Timing: Sendable {
        var intervalOverride: Duration?
        var timeLimitOverride: Duration?
        var debounce: Duration = .milliseconds(300)
        var followUp: Duration = .seconds(2)
    }

    public static let maxTimeLimit: Duration = .seconds(30)
    public static let tableRowCap = 5_000
    public static let chartPointCap = 2_000

    private let session: Session
    private let timing: Timing
    private let onEvent: @Sendable (RunnerEvent) -> Void
    private var connection: QueryConnection?

    private var widgets: [UUID: MetricsWidget] = [:]
    private var order: [UUID] = []
    private var inputs: [BoardInput] = []
    private var values: [String: String] = [:]
    private var results: [UUID: WidgetResult] = [:]
    private var nextDue: [UUID: ContinuousClock.Instant] = [:]
    private var lastSample: [UUID: (value: Double, at: ContinuousClock.Instant)] = [:]

    private var queue: [UUID] = []
    private var runningID: UUID?
    private var rerunAfter: Set<UUID> = []
    private var pumping = false
    private var paused = true
    private var closed = false
    private var token = 0
    private var currentToken = -1
    private var timedOut = false

    private var tickTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var dirtyNames: Set<String> = []

    public init(session: Session, onEvent: @escaping @Sendable (RunnerEvent) -> Void) {
        self.session = session
        self.timing = Timing()
        self.onEvent = onEvent
    }

    init(session: Session, timing: Timing, onEvent: @escaping @Sendable (RunnerEvent) -> Void) {
        self.session = session
        self.timing = timing
        self.onEvent = onEvent
    }

    // MARK: Board

    /// Sets the widgets, inputs and input values. New and changed widgets run (unless paused);
    /// widgets that did not change keep their results and their schedule.
    public func configure(widgets newWidgets: [MetricsWidget], inputs newInputs: [BoardInput], values newValues: [String: String]) {
        guard !closed else { return }
        let old = widgets
        widgets = Dictionary(newWidgets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        order = newWidgets.map(\.id)
        inputs = newInputs
        values = newValues
        for id in old.keys where widgets[id] == nil {
            results[id] = nil
            nextDue[id] = nil
            lastSample[id] = nil
            queue.removeAll { $0 == id }
        }
        let now = ContinuousClock.now
        for id in order {
            guard let w = widgets[id] else { continue }
            let changed = old[id].map { $0.sql != w.sql || $0.kind != w.kind || $0.perSecond != w.perSecond } ?? true
            if old[id]?.refreshSeconds != w.refreshSeconds || old[id] == nil {
                nextDue[id] = interval(of: w).map { now + $0 }
            }
            if changed {
                lastSample[id] = nil
                if old[id] != nil { results[id] = WidgetResult(widgetID: id) }
                if !paused { _ = enqueue(id, manual: false) }
            }
        }
    }

    /// Starts the schedule and runs every widget once.
    public func start() {
        guard !closed else { return }
        paused = false
        for id in order { _ = enqueue(id, manual: false) }
        startTicker()
    }

    /// Stops all runs after the current one. Use when the tab or window is not visible.
    public func pause() {
        paused = true
        queue.removeAll()
    }

    /// Runs every widget once now, then follows the schedule again.
    public func resume() {
        guard !closed, paused else { return }
        paused = false
        let now = ContinuousClock.now
        for id in order {
            if let w = widgets[id], let i = interval(of: w) { nextDue[id] = now + i }
            _ = enqueue(id, manual: false)
        }
        startTicker()
    }

    public var isPaused: Bool { paused }

    public func refresh(_ id: UUID) { _ = enqueue(id, manual: true) }

    public func refreshAll() { for id in order { _ = enqueue(id, manual: true) } }

    /// The user changed an input. After 300 ms of quiet, the widgets that use `$name` run again.
    public func setInput(name: String, value: String) {
        values[name] = value
        dirtyNames.insert(name)
        debounceTask?.cancel()
        let wait = timing.debounce
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.flushInputs()
        }
    }

    public func result(for id: UUID) -> WidgetResult? { results[id] }
    public var allResults: [WidgetResult] { order.compactMap { results[$0] } }

    /// Stops everything and closes the connection.
    public func close() async {
        closed = true
        tickTask?.cancel()
        debounceTask?.cancel()
        queue.removeAll()
        let c = connection
        connection = nil
        if let c {
            await c.cancel()
            let id = await c.connectionID
            await c.close()
            await OwnConnections.shared.remove(id)
        }
    }

    // MARK: Scheduling

    private func interval(of w: MetricsWidget) -> Duration? {
        if let o = timing.intervalOverride, w.refreshSeconds != nil { return o }
        return w.refreshSeconds.map { .seconds($0) }
    }

    private func timeLimit(for w: MetricsWidget) -> Duration {
        if let o = timing.timeLimitOverride { return o }
        guard let i = interval(of: w) else { return Self.maxTimeLimit }
        return min(i, Self.maxTimeLimit)
    }

    private func inFlight(_ id: UUID) -> Bool { runningID == id || queue.contains(id) }

    @discardableResult
    private func enqueue(_ id: UUID, manual: Bool) -> Bool {
        guard widgets[id] != nil, !closed else { return false }
        if inFlight(id) { return false }
        if manual {
            var r = results[id] ?? WidgetResult(widgetID: id)
            r.consecutiveFailures = 0
            results[id] = r
        }
        queue.append(id)
        pump()
        return true
    }

    private func startTicker() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                let wait = await self.sleepTime()
                try? await Task.sleep(for: wait)
            }
        }
    }

    private func sleepTime() -> Duration {
        let now = ContinuousClock.now
        guard let soonest = nextDue.values.min() else { return .seconds(1) }
        return min(max(soonest - now, .milliseconds(50)), .seconds(1))
    }

    private func tick() {
        guard !closed, !paused else { return }
        let now = ContinuousClock.now
        for id in order {
            guard let w = widgets[id], let due = nextDue[id], due <= now else { continue }
            let r = results[id] ?? WidgetResult(widgetID: id)
            let step = interval(of: w)
            if r.autoRefreshStopped {
                nextDue[id] = step.map { now + $0 }
                continue
            }
            if inFlight(id) {
                var r2 = r
                r2.skippedTicks += 1
                results[id] = r2
                onEvent(.updated(r2))
            } else {
                enqueue(id, manual: false)
            }
            var next = due + (step ?? .seconds(1))
            if next <= now { next = now + (step ?? .seconds(1)) }
            nextDue[id] = step == nil ? nil : next
        }
    }

    private func flushInputs() {
        let names = dirtyNames
        dirtyNames = []
        guard !closed else { return }
        for id in order {
            guard let w = widgets[id], !w.inputNames.isDisjoint(with: names) else { continue }
            if paused { continue }
            if !enqueue(id, manual: true), runningID == id { rerunAfter.insert(id) }
        }
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        Task { [weak self] in
            while let self, let id = await self.nextQueued() {
                await self.execute(id)
            }
            await self?.pumpFinished()
        }
    }

    private func nextQueued() -> UUID? {
        guard !closed, !queue.isEmpty else { return nil }
        let id = queue.removeFirst()
        runningID = id
        return id
    }

    private func pumpFinished() { pumping = false; if !queue.isEmpty { pump() } }

    // MARK: One run

    private func execute(_ id: UUID) async {
        defer {
            runningID = nil
            if rerunAfter.remove(id) != nil, !paused { _ = enqueue(id, manual: true) }
        }
        guard let widget = widgets[id] else { return }
        onEvent(.started(id))
        let limit = timeLimit(for: widget)
        var result = results[id] ?? WidgetResult(widgetID: id)
        let cap: Int
        switch widget.kind {
        case .table: cap = Self.tableRowCap
        case .scoreboard: cap = 1
        default: cap = Self.chartPointCap
        }
        let start = ContinuousClock.now
        do {
            let sql = try WidgetQuery.build(sql: widget.sql, inputs: inputs, values: values,
                                          // The server's own limit is only a backstop, a little later than ours:
                                          // SLEEP() and some others end quietly at the server limit, which would
                                          // hide the timeout from us.
                                          timeLimit: limit + .seconds(1))
            let conn = try await openConnection()
            token += 1
            currentToken = token
            timedOut = false
            let mine = token
            let watchdog = Task { [weak self] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await self?.timeout(mine)
            }
            let outcome: Result<StatementResult, Error>
            do { outcome = .success(try await conn.run(sql, rowLimit: cap)) } catch { outcome = .failure(error) }
            watchdog.cancel()
            // A cancel that already started must finish before the next query may begin.
            await watchdog.value
            let didTimeOut = timedOut
            currentToken = -1
            timedOut = false
            if closed { return }
            switch outcome {
            case .success(let r):
                result.columns = r.columns
                result.rows = r.rows
                result.duration = r.duration
                result.truncated = widget.kind == .scoreboard ? false : r.hitRowLimit
                result.error = nil
                result.lastUpdated = Date()
                result.consecutiveFailures = 0
                if widget.kind == .scoreboard && widget.perSecond { applyRate(id: id, to: &result) }
            case .failure(let error):
                result.duration = ContinuousClock.now - start
                result.consecutiveFailures += 1
                result.error = Self.message(for: error, timedOut: didTimeOut, limit: limit)
            }
        } catch {
            result.duration = ContinuousClock.now - start
            result.consecutiveFailures += 1
            result.error = Self.message(for: error, timedOut: false, limit: limit)
        }
        // Ticks skipped while this run was going were counted on the stored copy.
        result.skippedTicks = results[id]?.skippedTicks ?? result.skippedTicks
        results[id] = result
        onEvent(.updated(result))
    }

    private func timeout(_ mine: Int) async {
        guard mine == currentToken, runningID != nil else { return }
        timedOut = true
        await connection?.cancel()
    }

    private func openConnection() async throws -> QueryConnection {
        if let connection { return connection }
        let c = try await session.makeQueryConnection()
        connection = c
        await OwnConnections.shared.add(await c.connectionID)
        return c
    }

    /// Replaces a counter with how fast it grew since the last sample. The first sample has no rate yet,
    /// so a second one is taken soon.
    private func applyRate(id: UUID, to result: inout WidgetResult) {
        let now = ContinuousClock.now
        var current: Double?
        if let row = result.rows.first {
            let name = widgets[id]?.mapping.score
            let index = result.columns.firstIndex { $0.name == name } ?? max(0, result.columns.count - 1)
            if index < row.count, case .text(let s) = row[index] { current = Double(s) }
        }
        var rate: Double?
        if let current {
            if let prev = lastSample[id] {
                let dt = (now - prev.at).seconds
                if dt > 0.2, current >= prev.value { rate = (current - prev.value) / dt }
            } else {
                nextDue[id] = now + timing.followUp
            }
            lastSample[id] = (current, now)
        }
        let index = result.columns.firstIndex { $0.name == widgets[id]?.mapping.score } ?? max(0, result.columns.count - 1)
        var row = result.rows.first ?? []
        while row.count <= index { row.append(.null) }
        row[index] = rate.map { .text(String(format: "%.1f", $0)) } ?? .null
        result.rows = [row]
        if rate != nil, let w = widgets[id] { nextDue[id] = interval(of: w).map { now + $0 } }
    }

    static func message(for error: Error, timedOut: Bool, limit: Duration) -> String {
        if timedOut { return "Took longer than \(Int(limit.seconds.rounded())) s and was stopped." }
        if let e = error as? DataArmError {
            if case .server(let code, _, _) = e, code == 3024 {
                return "Took longer than \(Int(limit.seconds.rounded())) s and was stopped."
            }
            if case .cancelled = e { return "Stopped." }
            return ProcessList.describe(e)
        }
        return error.localizedDescription
    }
}

extension Duration {
    /// Whole and fractional seconds.
    public var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
