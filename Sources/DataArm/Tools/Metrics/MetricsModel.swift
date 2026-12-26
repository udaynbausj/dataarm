import AppKit
import DataArmCore

/// The one store of boards for the running app. Follows `--store-dir`, so test runs never touch real boards.
@MainActor
enum MetricsStores {
    private static var shared: MetricsBoardStore?

    static var store: MetricsBoardStore {
        if let shared { return shared }
        let dir = AppServices.shared?.options.storeDirectory?.appendingPathComponent("boards", isDirectory: true)
        let s = dir.map { MetricsBoardStore(directory: $0) } ?? MetricsBoardStore()
        shared = s
        return s
    }
}

/// Everything the Metrics tab knows: boards, the open board, the latest result of each widget, and what the
/// runner is allowed to do right now. The views only draw this and send changes back.
@MainActor
final class MetricsModel {
    let context: WorkspaceContext
    let store: MetricsBoardStore

    private(set) var boards: [MetricsBoard] = []
    private(set) var board: MetricsBoard?
    private(set) var results: [UUID: WidgetResult] = [:]
    private(set) var running: Set<UUID> = []
    /// The score before the latest successful refresh, for the change line.
    private(set) var scoreBefore: [UUID: Double] = [:]
    private var scoreNow: [UUID: Double] = [:]
    private(set) var inputValues: [String: String] = [:]
    private(set) var userPaused = false
    private(set) var pauseReason: ToolPauseReason? = .tabHidden
    private(set) var loaded = false
    private(set) var problem: String?
    var editing = false { didSet { if editing != oldValue { onStateChanged?() } } }

    var onBoardsChanged: (() -> Void)?
    /// The open board, its widgets or its inputs changed in a way that needs the cards rebuilt.
    var onBoardChanged: (() -> Void)?
    var onWidgetChanged: ((UUID) -> Void)?
    var onStateChanged: (() -> Void)?

    private var runner: WidgetRunner?
    private var opChain: Task<Void, Never>?
    private var saveChain: Task<Void, Never>?
    private var closed = false

    var isProduction: Bool { context.profile.environment == .production }
    var effectivelyPaused: Bool { userPaused || pauseReason != nil }

    init(context: WorkspaceContext, store: MetricsBoardStore? = nil) {
        self.context = context
        self.store = store ?? MetricsStores.store
    }

    // MARK: Boards

    func loadBoards(select preferred: UUID? = nil) async {
        do {
            let result = try await store.load()
            if !result.corruptFilesMovedTo.isEmpty {
                problem = "A damaged board file was moved aside: \(result.corruptFilesMovedTo[0].lastPathComponent)"
            }
            boards = try await store.boards(for: context.profile.id)
        } catch {
            problem = error.dataArmMessage
        }
        loaded = true
        onBoardsChanged?()
        let target = boards.first { $0.id == (preferred ?? board?.id) } ?? boards.first
        await select(target?.id)
    }

    func select(_ id: UUID?) async {
        if board?.id == id, runner != nil || id == nil {
            // Same board, but it may have been changed from outside (Add to Metrics Board).
            if let fresh = boards.first(where: { $0.id == id }), fresh != board {
                board = fresh
                onBoardChanged?()
                let widgets = fresh.widgets, inputs = fresh.inputs, values = inputValues
                runnerOp { await $0.configure(widgets: widgets, inputs: inputs, values: values) }
            }
            return
        }
        await stopRunner()
        results = [:]
        running = []
        scoreBefore = [:]
        scoreNow = [:]
        editing = false
        board = boards.first { $0.id == id }
        inputValues = board?.defaultInputValues ?? [:]
        onBoardChanged?()
        onStateChanged?()
        guard let board else { return }
        let runner = WidgetRunner(session: context.session) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        self.runner = runner
        await runner.configure(widgets: board.widgets, inputs: board.inputs, values: inputValues)
        applyRunState()
    }

    @discardableResult
    func createBoard(name: String, sample: Bool = false) async -> MetricsBoard? {
        var b = sample ? MetricsBoard.sampleServerOverview(connectionID: context.profile.id)
                       : MetricsBoard(name: name, connectionID: context.profile.id)
        if sample { b.name = name }
        if isProduction { b.widgets = b.widgets.map { var w = $0; if w.refreshSeconds != nil { w.refreshSeconds = max(w.refreshSeconds ?? 60, 60) }; return w } }
        do {
            let added = try await store.add(b)
            await loadBoards(select: added.id)
            return added
        } catch {
            problem = error.dataArmMessage
            onBoardsChanged?()
            return nil
        }
    }

    func renameBoard(_ id: UUID, to name: String) async {
        do { try await store.rename(id: id, to: name) } catch { problem = error.dataArmMessage }
        await loadBoards(select: board?.id)
    }

    func duplicateBoard(_ id: UUID) async {
        do {
            let copy = try await store.duplicate(id: id)
            await loadBoards(select: copy.id)
        } catch { problem = error.dataArmMessage; onBoardsChanged?() }
    }

    func deleteBoard(_ id: UUID) async {
        do { try await store.delete(id: id) } catch { problem = error.dataArmMessage }
        if board?.id == id { await stopRunner(); board = nil }
        await loadBoards()
    }

    func importBoard(from url: URL) async {
        do {
            var imported = try await store.importBoard(from: url)
            // Imported boards belong to the connection they were opened from, unless the user shares them wider.
            imported.connectionID = context.profile.id
            _ = try await store.update(imported)
            await loadBoards(select: imported.id)
        } catch { problem = error.dataArmMessage; onBoardsChanged?() }
    }

    func exportBoard(_ id: UUID, to url: URL) async {
        do { try await store.exportBoard(id: id, to: url) } catch { problem = error.dataArmMessage; onBoardsChanged?() }
    }

    func clearProblem() { problem = nil }

    /// Makes the open board usable on every connection, or only this one.
    func setBoardGlobal(_ global: Bool) {
        mutate { $0.connectionID = global ? nil : self.context.profile.id }
        Task { await loadBoards(select: board?.id) }
    }

    // MARK: Widgets and inputs

    /// New widgets refresh every 30 s, or every minute on a production connection.
    var defaultRefreshSeconds: Int { isProduction ? 60 : 30 }

    func addWidget(_ widget: MetricsWidget) {
        var w = widget
        let size = WidgetLayout.defaultSize(for: w.kind)
        w.layout = WidgetLayout(column: 0, row: board?.nextFreeRow ?? 0, width: size.width, height: size.height)
        mutate(reconfigure: true) { $0.widgets.append(w) }
        onBoardChanged?()
    }

    func updateWidget(_ widget: MetricsWidget) {
        mutate(reconfigure: true) { b in
            if let i = b.widgets.firstIndex(where: { $0.id == widget.id }) { b.widgets[i] = widget }
        }
        onBoardChanged?()
    }

    func deleteWidget(_ id: UUID) {
        mutate(reconfigure: true) { $0.widgets.removeAll { $0.id == id } }
        results[id] = nil
        onBoardChanged?()
    }

    func duplicateWidget(_ id: UUID) {
        guard let w = board?.widgets.first(where: { $0.id == id }) else { return }
        var copy = w
        copy.id = UUID()
        copy.title = w.title + " copy"
        copy.layout.row = board?.nextFreeRow ?? 0
        copy.layout.column = 0
        mutate(reconfigure: true) { $0.widgets.append(copy) }
        onBoardChanged?()
    }

    /// The user finished moving or resizing cards.
    func setLayouts(_ widgets: [MetricsWidget]) {
        mutate { b in
            for w in widgets { if let i = b.widgets.firstIndex(where: { $0.id == w.id }) { b.widgets[i].layout = w.layout } }
        }
    }

    func setInputs(_ inputs: [BoardInput]) {
        let names = Set(inputs.map(\.name))
        inputValues = inputValues.filter { names.contains($0.key) }
        for i in inputs where inputValues[i.name] == nil { inputValues[i.name] = i.defaultValue }
        mutate(reconfigure: true) { $0.inputs = inputs }
        onBoardChanged?()
    }

    func setInputValue(name: String, value: String) {
        inputValues[name] = value
        runnerOp { await $0.setInput(name: name, value: value) }
    }

    private func mutate(reconfigure: Bool = false, _ change: (inout MetricsBoard) -> Void) {
        guard var b = board else { return }
        change(&b)
        board = b
        if let i = boards.firstIndex(where: { $0.id == b.id }) { boards[i] = b }
        let saved = b
        let store = store
        let prev = saveChain
        saveChain = Task { [weak self] in
            await prev?.value
            do { _ = try await store.update(saved) } catch {
                await MainActor.run { self?.problem = error.dataArmMessage; self?.onBoardsChanged?() }
            }
        }
        if reconfigure {
            let widgets = b.widgets, inputs = b.inputs, values = inputValues
            runnerOp { await $0.configure(widgets: widgets, inputs: inputs, values: values) }
        }
    }

    // MARK: Running

    func refreshAll() { runnerOp { await $0.refreshAll() } }
    func refresh(_ id: UUID) { runnerOp { await $0.refresh(id) } }

    func setUserPaused(_ paused: Bool) {
        userPaused = paused
        onStateChanged?()
        applyRunState()
    }

    func setPauseReason(_ reason: ToolPauseReason?) {
        guard reason != pauseReason else { return }
        pauseReason = reason
        onStateChanged?()
        applyRunState()
    }

    private func applyRunState() {
        let pause = effectivelyPaused
        runnerOp { runner in
            if pause { await runner.pause() } else { await runner.resume() }
        }
    }

    private func runnerOp(_ op: @escaping @Sendable (WidgetRunner) async -> Void) {
        guard let runner else { return }
        let prev = opChain
        opChain = Task {
            await prev?.value
            await op(runner)
        }
    }

    private func handle(_ event: RunnerEvent) {
        guard !closed else { return }
        switch event {
        case .started(let id):
            running.insert(id)
            onWidgetChanged?(id)
        case .updated(let r):
            let old = results[r.widgetID]
            results[r.widgetID] = r
            let finished = r.lastUpdated != old?.lastUpdated || r.consecutiveFailures != old?.consecutiveFailures
            if finished { running.remove(r.widgetID) }
            if r.error == nil, r.lastUpdated != old?.lastUpdated, let w = board?.widgets.first(where: { $0.id == r.widgetID }),
               w.kind == .scoreboard, let v = Self.score(of: r, mapping: w.mapping) {
                scoreBefore[r.widgetID] = scoreNow[r.widgetID]
                scoreNow[r.widgetID] = v
            }
            onWidgetChanged?(r.widgetID)
        }
    }

    static func score(of r: WidgetResult, mapping: WidgetMapping) -> Double? {
        guard let row = r.rows.first else { return nil }
        let i = r.columns.firstIndex { $0.name == mapping.score } ?? 0
        guard i < row.count, case .text(let s) = row[i] else { return nil }
        return ChartData.number(s)
    }

    private func stopRunner() async {
        let r = runner
        runner = nil
        let prev = opChain
        opChain = nil
        await prev?.value
        await r?.close()
    }

    /// Waits for the board file writes (local), not for any query.
    func flushSaves() async { await saveChain?.value }

    func close() async {
        closed = true
        await saveChain?.value
        await stopRunner()
    }

    // MARK: Load note

    /// "6 widgets · ~9 queries/min" on a production connection.
    var loadNote: String? {
        guard isProduction, let board, !board.widgets.isEmpty else { return nil }
        let q = board.queriesPerMinute
        let widgets = "\(board.widgets.count) widget\(board.widgets.count == 1 ? "" : "s")"
        return q == 0 ? "\(widgets) · refreshes only on request" : "\(widgets) · ~\(Int(q.rounded(.up))) queries/min"
    }
}
