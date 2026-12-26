import AppKit
import DataArmCore

/// Makes console tabs: DataGrip names (`console.sql`, `console_1.sql` …, per connection), tabs opened from the
/// consoles tree, a favourite or the history, and the consoles that were open when the window last closed.
@MainActor
enum QueryTabs {
    struct Pending {
        var savedQueryID: UUID?
        var pad: Scratchpad?
        var database: String?
    }

    /// Set right before `context.openQueryTab` so the factory knows what the tab is for.
    private static var pending: Pending?
    /// Console names per connection, as last read from the store plus the ones made since.
    private static var knownNames: [UUID: Set<String>] = [:]
    private static var orders: [UUID: Int] = [:]

    /// Drops what is remembered in memory about a deleted connection.
    static func forget(connection id: UUID) {
        knownNames[id] = nil
        orders[id] = nil
    }
    private static var debugFlagsUsed = false
    private static var live: [WeakTab] = []

    private struct WeakTab { weak var tab: QueryTab? }

    static func make(initialSQL: String?, context: WorkspaceContext) -> WorkspaceTabContent {
        let p = pending
        pending = nil
        let id = context.profile.id
        let pad: Scratchpad
        if let given = p?.pad {
            pad = given
            orders[id] = max(orders[id] ?? 0, given.order + 1)
        } else {
            let order = orders[id] ?? 0
            orders[id] = order + 1
            pad = Scratchpad(title: nextName(for: id), text: initialSQL ?? "", savedQueryID: p?.savedQueryID, order: order,
                             database: p?.database ?? context.currentDatabase)
        }
        knownNames[id, default: []].insert(pad.title)
        ConsoleFocusWatcher.installOnce()
        let tab = QueryTab(context: context, pad: pad, stored: p?.pad != nil)
        live = live.filter { $0.tab != nil } + [WeakTab(tab: tab)]
        if p?.pad == nil { Task { await tab.saveNow() } }
        if !debugFlagsUsed, QueryDebugFlags.isRequested {
            debugFlagsUsed = true
            QueryDebugFlags.apply(to: tab)
        }
        return tab
    }

    /// The lowest free `console_N.sql` of this connection.
    static func nextName(for connectionID: UUID) -> String {
        let open = live.compactMap(\.tab).filter { $0.context.profile.id == connectionID && !$0.isClosed }.map(\.consoleName)
        return ConsoleNaming.next(taken: (knownNames[connectionID] ?? []).union(open))
    }

    static func noteNames(_ names: [String], for connectionID: UUID) {
        knownNames[connectionID] = Set(names)
    }

    /// A new console with `sql`, in `database` if given. `title` is ignored: consoles are named like DataGrip's.
    static func open(sql: String?, title: String? = nil, savedQueryID: UUID? = nil, database: String? = nil,
                     context: WorkspaceContext) {
        pending = Pending(savedQueryID: savedQueryID, pad: nil, database: database)
        context.openQueryTab(initialSQL: sql)
        pending = nil
    }

    /// The tab showing console `id`, if it is open.
    static func tab(for id: UUID) -> QueryTab? {
        live.first { $0.tab?.scratchpadID == id && $0.tab?.isClosed == false }?.tab
    }

    static func openIDs(connectionID: UUID) -> Set<UUID> {
        Set(live.compactMap { $0.tab }.filter { $0.context.profile.id == connectionID && !$0.isClosed }.map(\.scratchpadID))
    }

    /// Every open console tab.
    static var openTabs: [QueryTab] { live.compactMap(\.tab).filter { !$0.isClosed } }

    /// Focuses its tab, or opens one.
    static func openScratchpad(_ id: UUID, context: WorkspaceContext) async {
        if let t = tab(for: id) {
            context.showTab(t)
            return
        }
        guard let pad = await QueryStores.consoles(for: context.profile.id).get(id) else { return }
        pending = Pending(savedQueryID: nil, pad: pad, database: nil)
        context.openQueryTab(initialSQL: pad.text)
        pending = nil
    }

    /// A tab for console `id` of a connection that is not connected yet. It shows at once with its text; Run waits
    /// until `restoreScratchpads` attaches it to the live connection.
    static func makePending(console id: UUID, profile: ConnectionProfile) async -> QueryTab? {
        if let t = tab(for: id) { return t }
        guard var pad = await QueryStores.consoles(for: profile.id).get(id) else { return nil }
        pad.isOpen = true
        let context = WorkspaceContext(session: Session(profile: profile, password: nil), profile: profile,
                                       currentDatabase: pad.database ?? profile.database)
        let tab = QueryTab(context: context, pad: pad, stored: true, pending: true)
        knownNames[profile.id, default: []].insert(pad.title)
        live = live.filter { $0.tab != nil } + [WeakTab(tab: tab)]
        return tab
    }

    /// The connection is live: waiting tabs attach to it, and every console that was open when its window last
    /// closed comes back.
    static func restoreScratchpads(context: WorkspaceContext) {
        let store = QueryStores.consoles(for: context.profile.id)
        let id = context.profile.id
        for t in live.compactMap(\.tab) where t.isPending && t.context.profile.id == id && !t.isClosed {
            t.attach(to: context)
        }
        Task { @MainActor in
            let all = await store.all()
            noteNames(all.map(\.title), for: id)
            for p in all { orders[id] = max(orders[id] ?? 0, p.order + 1) }
            for p in await store.open() where tab(for: p.id) == nil {
                pending = Pending(savedQueryID: nil, pad: p, database: nil)
                context.openQueryTab(initialSQL: p.text)
                pending = nil
            }
        }
    }

    /// The tree renamed a console; its tab follows.
    static func renamed(_ id: UUID, to title: String) {
        tab(for: id)?.setConsoleName(title)
    }
}

/// A console tab: SQL editor on top, results below. Belongs to one connection and always runs there.
@MainActor
final class QueryTab: NSObject, WorkspaceTabContent, NSMenuItemValidation, GridViewDelegate, NSSplitViewDelegate {
    /// `console.sql [Local Docker]`
    var tabTitle: String { ConsoleNaming.tabTitle(consoleName, connection: context.profile.name) }
    /// `console.sql`, `console_1.sql` or the user's name, always ending in `.sql`.
    private(set) var consoleName: String
    var tabIcon: NSImage? { ShellTheme.symbol("terminal", size: 12, description: "Console") }
    var view: NSView { root }
    /// Consoles save themselves; the dot on the tab means a Manual transaction has uncommitted changes.
    var hasUnsavedChanges: Bool { runner.hasChanges }

    /// What the console's Output tab shows.
    let output = OutputLog()
    /// The user's Auto/Manual choice for this console; nil follows the connection's default.
    private var manualChoice: Bool?
    /// Tests answer the Commit / Rollback / Cancel question here instead of a sheet.
    static var transactionAnswerOverride: ((_ reason: String) -> TransactionAnswer)?
    enum TransactionAnswer: String { case commit = "Commit", rollback = "Rollback", cancel = "Cancel" }
    /// The buttons the question offers, in order.
    static let transactionChoices: [TransactionAnswer] = [.commit, .rollback, .cancel]

    /// Until the connection is live (a console opened from the tree of a connection that is not connected yet)
    /// this is a stand-in whose session never opens.
    private(set) var context: WorkspaceContext
    /// Waiting for its connection: the text can be edited, nothing can run.
    private(set) var isPending: Bool
    let editor = SQLEditorView()
    let bar = QueryBar()
    let connectBanner = ConnectBannerView()
    private(set) var runner: QueryRunner
    private(set) var marker: SyntaxMarker!
    private(set) var cache: SchemaCache
    private var completion: QueryCompletionSource!

    let root = QueryRootView()
    private let mainSplit = NSSplitView()
    private let lower = NSView()
    /// Output, Result 1, Result 2 …
    let strip = ResultTabsView()
    /// The info line under a result.
    let infoBar = ResultInfoBar()
    /// The row of buttons over a result.
    let toolbar = ResultToolbarView()
    /// The chart that stands in for the grid while a result is shown as a chart.
    private(set) lazy var chart = ResultChartView()
    /// Pin, name and view mode of each item; same order as `items`.
    private(set) var meta: [ResultMeta] = []
    /// While a result is reloaded in place: its index in `items`.
    private(set) var replacing: Int?
    private var copyTask: Task<Void, Never>?
    /// What the last copy put on the pasteboard, for tests.
    private(set) var lastCopyText: String?
    /// The status line text of the last copy, for tests.
    private(set) var lastCopyStatus: String?
    private(set) lazy var outputView = OutputView(log: output)
    /// Which tab of the strip is on screen.
    private(set) var selectedTab: ResultTab = .output
    /// For each item, its entry in the Output log.
    private var itemOutputIndex: [Int] = []
    var isShowingOutput: Bool { !outputView.isHidden }
    let banner = LimitBannerView()
    /// Quiet notes about the shown result (frozen reads, a reopened connection).
    let resultNotes = ResultNotesView()
    /// Search box and one chip per column filter, over the result. Shown by ⌘F or while anything filters.
    let filterStrip = GridFilterStrip(showsSearch: true, searchPlaceholder: "Search all columns")
    private var stripPinned = false
    private var searchTask: Task<Void, Never>?
    private let resultArea = NSView()
    let grid = GridView()
    let message = QueryMessageView()
    /// The Plan result tab: diagram, tree and raw text (see PlanView.swift).
    let planView = PlanView()

    private(set) var items: [QueryResultItem] = []
    private(set) var selectedIndex = 0
    private(set) var gridSource: ResultGridSource?
    private(set) var lastReport: QueryRunReport?
    /// The run in flight; the self-test awaits it.
    private(set) var runTask: Task<QueryRunReport, Never>?
    private var runTimer: Timer?
    private var runStart = ContinuousClock.now
    private var sortTask: Task<Void, Never>?
    private var starTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private(set) var saveDirty = false
    /// The text the file held when this tab last wrote or read it. A different file text means it changed outside.
    var syncedText = ""
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var splitRestored = false
    private var awaitingFirstResult = false
    private(set) var confirmAlert: NSAlert?

    let scratchpadID: UUID
    private let padOrder: Int
    private(set) var savedQueryID: UUID?
    /// The user named it.
    private(set) var renamed: Bool
    /// Written to the store at least once.
    private var stored = false
    /// Deleted from the tree: nothing is written for it any more.
    private(set) var forgotten = false
    /// The user closed the tab; the object may live on a moment, but it no longer counts as open.
    private(set) var isClosed = false

    /// The list deleted this scratchpad; its tab is about to close.
    func forgetScratchpad() {
        forgotten = true
        saveTask?.cancel()
        saveDirty = false
    }

    init(context: WorkspaceContext, pad: Scratchpad, stored: Bool = false, pending: Bool = false) {
        self.context = context
        self.isPending = pending
        self.stored = stored
        self.consoleName = pad.title
        self.scratchpadID = pad.id
        self.padOrder = pad.order
        self.savedQueryID = pad.savedQueryID
        self.renamed = pad.renamed
        self.syncedText = pad.text
        self.manualChoice = pad.manualCommit
        let text = pad.text
        let database = pad.database ?? context.currentDatabase
        self.cache = SchemaCache.shared(for: context.session)
        runner = QueryRunner(session: context.session, profile: context.profile, database: database,
                             history: QueryStores.history(for: context.profile.id))
        let start = context.profile
        runner.currentProfile = { [weak context] in context?.profile ?? start }
        super.init()
        marker = SyntaxMarker(editor: editor, session: context.session, database: { [weak self] in self?.runner.database })
        completion = QueryCompletionSource(cache: cache, currentDatabase: { [weak self] in self?.runner.database })
        editor.completionSource = completion
        if !pending { cache.ensureLoaded(runner.database) }
        build()
        wire()
        editor.text = text
        if !text.isEmpty { marker.recheckAll() }
        showEmpty()
        refreshStar()
        if pending { showConnectionPhase() }
        connectionDidChange()
    }

    /// The runner's own read-only check reads the connection's current profile, not a copy from when the tab opened.
    private func followContextProfile() {
        let start = context.profile
        runner.currentProfile = { [weak self] in self?.context.profile ?? start }
    }

    /// Why a write was refused. Says so when the saved settings now allow writes but this connection has not reconnected.
    private var blockedSummary: String { ReadOnlyWording.blocked(writeAfterReconnect: context.writeAfterReconnect) }

    /// Writable production starts in Manual; read-only connections have no transactions to manage.
    static func defaultManual(for p: ConnectionProfile) -> Bool { p.environment == .production && !p.readOnly }

    /// After init and attach: the bar's connection name, Tx mode and schema list follow the connection.
    private func connectionDidChange() {
        let p = context.profile
        bar.setConnection(name: p.name, production: p.environment == .production)
        runner.preset(manual: !p.readOnly && (manualChoice ?? Self.defaultManual(for: p)))
        refreshTransaction()
        editor.wrapsLines = QuerySettings.wrapLines
        loadDatabases()
    }

    /// The schema chooser's list, read off the main thread.
    func loadDatabases() {
        guard !isPending else { bar.setDatabases([], selected: runner.database); return }
        let session = context.session
        Task { [weak self] in
            let names = (try? await session.schema.databases()) ?? []
            guard let self else { return }
            self.bar.setDatabases(names, selected: self.runner.database)
        }
    }

    /// The schema chooser: `USE` it now, remember it for this console.
    func chooseDatabase(_ name: String) {
        guard !runner.isRunning else { NSSound.beep(); bar.setDatabase(runner.database); return }
        Task {
            do {
                try await runner.use(database: name)
                bar.setDatabase(name)
                cache.ensureLoaded(name)
                marker.scheduleServerCheck(after: .milliseconds(50))
                await saveNow()
            } catch {
                bar.setDatabase(runner.database)
                output.append(OutputEntry(time: Date(), kind: .error, statement: nil, summary: error.dataArmMessage, title: "USE \(name)"))
            }
        }
    }

    // MARK: Transactions

    private func refreshTransaction() {
        bar.setTransaction(manual: runner.manualCommit, open: runner.transactionOpen, changes: runner.hasChanges,
                           visible: !context.profile.readOnly)
        if runner.lostTransaction {
            runner.clearLostTransaction()
            output.append(OutputEntry(time: Date(), kind: .error, statement: nil,
                                      summary: "The connection was lost. The server rolled the open transaction back.",
                                      title: "Transaction"))
        }
        context.contentDidChange(self)
    }

    /// Tx: Auto ⌄ / Manual. Leaving Manual with changes asks first; MySQL would commit them on its own.
    func setManual(_ manual: Bool) async {
        if !manual, runner.hasChanges {
            switch await askAboutTransaction("Switch to Auto commit?") {
            case .cancel: refreshTransaction(); return
            case .commit: await endTransaction(commit: true)
            case .rollback: await endTransaction(commit: false)
            }
        }
        do {
            try await runner.setManualCommit(manual)
            manualChoice = manual
            await saveNow()
        } catch {
            output.append(OutputEntry(time: Date(), kind: .error, statement: nil, summary: error.dataArmMessage, title: "Transaction mode"))
        }
        refreshTransaction()
    }

    /// Commit ✓ and Rollback ↶.
    func endTransaction(commit: Bool) async {
        let had = runner.transactionOpen || runner.hasChanges
        do {
            try await runner.endTransaction(commit: commit)
            output.append(OutputEntry(time: Date(), kind: .transaction, statement: nil,
                                      summary: had ? (commit ? "Committed." : "Rolled back.") : "Nothing to \(commit ? "commit" : "roll back").",
                                      title: commit ? "COMMIT" : "ROLLBACK"))
        } catch {
            output.append(OutputEntry(time: Date(), kind: .error, statement: nil, summary: error.dataArmMessage,
                                      title: commit ? "COMMIT" : "ROLLBACK"))
        }
        refreshTransaction()
    }

    /// Commit / Rollback / Cancel. Never commits on its own. With no window to ask in, it rolls back.
    func askAboutTransaction(_ reason: String) async -> TransactionAnswer {
        if let o = Self.transactionAnswerOverride { return o(reason) }
        guard let window = root.window else { return .rollback }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(consoleName) has uncommitted changes"
        alert.informativeText = "\(reason) Commit them, roll them back, or cancel."
        for a in Self.transactionChoices { alert.addButton(withTitle: a.rawValue) }
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[2].keyEquivalent = "\u{1b}"
        return await withCheckedContinuation { cont in
            alert.beginSheetModal(for: window) { r in
                cont.resume(returning: r == .alertFirstButtonReturn ? .commit : r == .alertSecondButtonReturn ? .rollback : .cancel)
            }
        }
    }

    /// Explain Plan (⌥⌘↩): `EXPLAIN` the statement at the caret, only when it cannot change anything.
    /// Explain Analyze runs the statement for real, so it is SELECT only and asks first.
    func explain(analyze: Bool) {
        lastExplainAnalyze = analyze
        guard !isPending, !runner.isRunning, let st = statements(for: .current).first else { NSSound.beep(); return }
        guard let sql = Self.explainSQL(for: st.text, analyze: analyze) else {
            output.append(OutputEntry(time: Date(), kind: .blocked, statement: st,
                                      summary: analyze ? "Explain Analyze runs only a SELECT." : "Explain Plan runs only for statements that cannot change data."))
            showOutput()
            return
        }
        let plan = SQLStatement(text: sql, range: st.range, endOffset: st.endOffset)
        if analyze, let window = root.window, Self.transactionAnswerOverride == nil {
            let alert = NSAlert()
            alert.messageText = "Run the statement to measure it?"
            alert.informativeText = "EXPLAIN ANALYZE runs the SELECT on \(context.profile.name) and reports real times."
            alert.addButton(withTitle: "Explain Analyze")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] r in
                guard r == .alertFirstButtonReturn else { return }
                MainActor.assumeIsolated { self?.start([plan], title: "Plan", askedBy: .dataarm) }
            }
            return
        }
        start([plan], title: "Plan", askedBy: .dataarm)
    }

    private var lastExplainAnalyze = false

    /// Explain Analyze really runs the query, so it asks first.
    static func explainNeedsConfirmation(analyze: Bool) -> Bool { analyze }

    /// The statement Explain acts on: the selection if there is one, else the one under the caret.
    func statementsForExplain() -> SQLStatement? { statements(for: .current).first }

    /// The Plan result is drawn by `PlanView` instead of the grid.
    private func showPlanIfNeeded(_ index: Int, _ r: StatementResult) {
        guard items[index].title == "Plan", let cell = r.rows.first?.first, case .text(let text) = cell else { return }
        var original = items[index].statement.text
        for prefix in ["EXPLAIN ANALYZE ", "EXPLAIN FORMAT=JSON "] where original.hasPrefix(prefix) { original = String(original.dropFirst(prefix.count)) }
        planView.load(text: text, statement: original)
        let planStatement = SQLStatement(text: original, range: items[index].statement.range, endOffset: items[index].statement.endOffset)
        planView.onRefresh = { [weak self] in self?.explain(analyze: self?.lastExplainAnalyze ?? false) }
        planView.onOpenTable = { [weak self] name in
            guard let self else { return }
            context.openTable(TableSummary(database: runner.database ?? context.profile.database ?? "", name: name, kind: .table))
        }
        planView.onShowIndexes = { [weak self] name in
            guard let self else { return }
            context.showStructure(of: TableSummary(database: runner.database ?? context.profile.database ?? "", name: name, kind: .table))
        }
        planView.onHighlight = { [weak self] name in self?.highlightInEditor(name, statement: planStatement) }
        planView.onVisibility = { [weak self] shown in self?.planVisibilityChanged(shown) }
        if runner.isRunning { pendingClassicExplain = "EXPLAIN " + original }
        planView.onAnalyze = { [weak self] in self?.explain(analyze: true) }
        planView.onSelectStatement = { [weak self] in self?.selectInEditor(SQLStatement(text: original, range: self?.items[index].statement.range ?? NSRange(), endOffset: self?.items[index].statement.endOffset ?? 0)) }
        grid.isHidden = true
        filterStrip.isHidden = true
        toolbar.isHidden = true
        infoBar.isHidden = true
        planView.isHidden = false
        planVisibilityChanged(true)
    }

    private var pendingClassicExplain: String?
    private(set) var planClassicTask: Task<Void, Never>?
    private var planHighlight: NSRange?
    private var editorFractionBeforePlan: CGFloat?
    private var splitTween: Timer?

    /// The classic EXPLAIN table is read once the plan's own run is over, on the same connection.
    private func loadClassicExplain() {
        guard let sql = pendingClassicExplain else { return }
        pendingClassicExplain = nil
        planClassicTask = Task { [weak self] in
            let r = await self?.runner.sideQuery(sql)
            self?.planView.setClassic(r)
        }
    }

    /// Marks the table (or alias) of the selected plan step in the editor. nil clears the mark.
    private func highlightInEditor(_ name: String?, statement: SQLStatement) {
        guard let lm = editor.textView.layoutManager, let storage = editor.textView.textStorage else { return }
        if let old = planHighlight, old.upperBound <= storage.length { lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old) }
        planHighlight = nil
        guard let name, let at = relocate(statement), let r = PlanAliases.referenceRange(of: name, in: statement.text) else { return }
        let shifted = NSRange(location: at + r.location, length: r.length)
        guard shifted.upperBound <= storage.length else { return }
        lm.addTemporaryAttribute(.backgroundColor, value: Theme.Colors.accent.withAlphaComponent(0.28), forCharacterRange: shifted)
        planHighlight = shifted
        editor.textView.scrollRangeToVisible(shifted)
    }

    /// The Plan tab needs room: results get at least 55% of the console while it shows; the person's divider comes back after.
    private var planLayoutPending = false
    private func planVisibilityChanged(_ shown: Bool) {
        // Showing a result hides the Plan tab and shows it again in one turn; only the end state counts.
        guard !planLayoutPending else { return }
        planLayoutPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.planLayoutPending = false
                self.applyPlanLayout(self.planView.isHidden == false)
            }
        }
    }

    private func applyPlanLayout(_ shown: Bool) {
        let total = mainSplit.bounds.height
        guard splitRestored, total > 200 else { return }
        if shown {
            guard editorFractionBeforePlan == nil, editor.frame.height > total * 0.36 else { return }
            editorFractionBeforePlan = editor.frame.height / total
            moveDivider(to: (total * 0.36).rounded())
        } else if let f = editorFractionBeforePlan {
            editorFractionBeforePlan = nil
            moveDivider(to: (total * f).rounded())
        }
    }

    private func moveDivider(to target: CGFloat) {
        splitTween?.invalidate()
        let from = editor.frame.height
        let start = CFAbsoluteTimeGetCurrent()
        splitTween = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let k = min(1, (CFAbsoluteTimeGetCurrent() - start) / 0.18)
                let eased = 1 - pow(1 - k, 3)
                self.mainSplit.setPosition((from + (target - from) * eased).rounded(), ofDividerAt: 0)
                if k >= 1 { t.invalidate() }
            }
        }
    }

    /// The EXPLAIN text, or nil when the statement may not be explained.
    static func explainSQL(for sql: String, analyze: Bool) -> String? {
        let word = QueryScript.firstWord(sql)
        guard !["EXPLAIN", "DESCRIBE", "DESC", "SHOW", "USE", "SET"].contains(word) else { return nil }
        // EXPLAIN ANALYZE runs the statement. The word check is not enough: `WITH ... DELETE` starts with WITH.
        if analyze { return ["SELECT", "WITH"].contains(word) && StatementCheck.isReadOnly(sql) ? "EXPLAIN ANALYZE " + sql : nil }
        // Plain EXPLAIN never runs the statement, so it is safe for writes too, also on read-only connections.
        return ["SELECT", "WITH", "TABLE", "VALUES", "INSERT", "UPDATE", "DELETE", "REPLACE"].contains(word) ? "EXPLAIN FORMAT=JSON " + sql : nil
    }

    /// The connection is live now: run there from here on.
    func attach(to live: WorkspaceContext) {
        guard isPending, live.profile.id == context.profile.id else { return }
        let database = runner.database
        let old = marker
        Task { await old?.close() }
        context = live
        isPending = false
        cache = SchemaCache.shared(for: live.session)
        runner = QueryRunner(session: live.session, profile: live.profile, database: database,
                             history: QueryStores.history(for: live.profile.id))
        followContextProfile()
        marker = SyntaxMarker(editor: editor, session: live.session, database: { [weak self] in self?.runner.database })
        completion = QueryCompletionSource(cache: cache, currentDatabase: { [weak self] in self?.runner.database })
        editor.completionSource = completion
        cache.ensureLoaded(runner.database)
        marker.recheckAll()
        showConnectionPhase()
        context.contentDidChange(self)
    }

    /// While waiting for the connection: "Connecting…", or why it is not connected with Retry.
    func showConnectionPhase() {
        guard isPending else {
            connectBanner.isHidden = true
            bar.setWaiting(nil)
            return
        }
        let wc = root.window?.windowController as? WorkspaceWindowController
        let name = context.profile.name
        switch wc?.phases[context.profile.id] {
        case .connecting?, .reconnecting?:
            connectBanner.show(.connecting, text: "Connecting to \(name)…")
            bar.setWaiting("Connecting…")
        case .failed(let m)?, .lost(let m)?:
            connectBanner.show(.failed, text: "Could not connect to \(name). \(m)")
            bar.setWaiting("Not connected")
        default:
            connectBanner.show(.idle, text: "\(name) is not connected.")
            bar.setWaiting("Not connected")
        }
    }

    /// Retry (or Connect) in the banner: through the workspace, which asks about write access on production.
    private func retryConnect() {
        guard let wc = root.window?.windowController as? WorkspaceWindowController else { return }
        wc.connect(context.profile)
    }

    // MARK: Layout

    private func build() {
        root.tab = self

        mainSplit.isVertical = false
        mainSplit.dividerStyle = .thin
        mainSplit.delegate = self
        mainSplit.addArrangedSubview(editor)
        mainSplit.addArrangedSubview(lower)
        mainSplit.setHoldingPriority(.init(260), forSubviewAt: 0)
        mainSplit.setHoldingPriority(.init(250), forSubviewAt: 1)

        mainSplit.translatesAutoresizingMaskIntoConstraints = false
        connectBanner.translatesAutoresizingMaskIntoConstraints = false
        connectBanner.isHidden = true
        connectBanner.onRetry = { [weak self] in self?.retryConnect() }
        let outer = NSStackView(views: [connectBanner, bar, mainSplit])
        outer.orientation = .vertical
        outer.spacing = 0
        outer.detachesHiddenViews = true
        outer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: root.topAnchor),
            outer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            connectBanner.widthAnchor.constraint(equalTo: outer.widthAnchor),
            bar.widthAnchor.constraint(equalTo: outer.widthAnchor),
            mainSplit.widthAnchor.constraint(equalTo: outer.widthAnchor),
        ])

        grid.dataSource = nil
        grid.delegate = self
        grid.emptyMessage = "No rows"
        outputView.isHidden = true
        outputView.onSelectStatement = { [weak self] st in self?.selectInEditor(st) }
        chart.isHidden = true
        planView.isHidden = true
        for v in [grid, chart, message, outputView, planView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            resultArea.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: resultArea.topAnchor),
                v.bottomAnchor.constraint(equalTo: resultArea.bottomAnchor),
                v.leadingAnchor.constraint(equalTo: resultArea.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: resultArea.trailingAnchor),
            ])
        }
        resultArea.setContentHuggingPriority(.defaultLow, for: .vertical)
        resultArea.setContentCompressionResistancePriority(.init(1), for: .vertical)

        filterStrip.isHidden = true
        filterStrip.onSearch = { [weak self] text in self?.searchChanged(text) }
        filterStrip.onSearchDone = { [weak self] in self?.searchDone() }
        filterStrip.onRemove = { [weak self] column in self?.removeColumnFilter(column) }
        filterStrip.onClick = { [weak self] column in self?.grid.showColumnPopover(column: column) }
        filterStrip.onClearAll = { [weak self] in self?.clearResultFilters() }

        infoBar.isHidden = true
        toolbar.isHidden = true
        let stack = NSStackView(views: [strip, toolbar, banner, resultNotes, filterStrip, resultArea, infoBar])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.distribution = .fill
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        lower.addSubview(stack)
        for v in [strip, toolbar, banner, resultNotes, filterStrip, resultArea, infoBar] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: lower.topAnchor),
            stack.bottomAnchor.constraint(equalTo: lower.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: lower.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: lower.trailingAnchor),
        ])
        strip.isHidden = true
        banner.isHidden = true
        resultNotes.isHidden = true
        bar.setDatabase(runner.database)
        bar.setInfo("")
        root.onLayout = { [weak self] in self?.restoreSplitIfNeeded() }
    }

    private func restoreSplitIfNeeded() {
        guard !splitRestored, mainSplit.bounds.height > 100 else { return }
        splitRestored = true
        mainSplit.setPosition((mainSplit.bounds.height * QuerySettings.editorFraction).rounded(), ofDividerAt: 0)
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, 64)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.height - 110)
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Remember only what the user dragged, not what window resizing did.
        guard splitRestored, NSApp.currentEvent?.type == .leftMouseDragged else { return }
        guard let split = notification.object as? NSSplitView else { return }
        if split === mainSplit, mainSplit.bounds.height > 0 {
            QuerySettings.editorFraction = editor.frame.height / mainSplit.bounds.height
        }
    }

    // MARK: Wiring

    private func wire() {
        editor.onRunCurrentStatement = { [weak self] _ in self?.run(.current) }
        editor.onRunSelectionOrAll = { [weak self] _, isSelection in self?.run(isSelection ? .selection : .all) }
        editor.onTextChange = { [weak self] in self?.textChanged() }
        editor.onCursorMove = { [weak self] _, _ in self?.cursorMoved() }
        bar.onRun = { [weak self] in self?.run(.current) }
        bar.onRunAll = { [weak self] in self?.run(.selection) }
        bar.onStop = { [weak self] in self?.cancelRun() }
        bar.onStar = { [weak self] in self?.toggleFavourite() }
        bar.onServerCheckToggle = { [weak self] in self?.marker.serverSettingChanged() }
        bar.onWrapToggle = { [weak self] in self?.editor.wrapsLines = QuerySettings.wrapLines }
        bar.onRowLimit = { QuerySettings.rowLimit = $0 }
        bar.onHistory = { [weak self] in
            (self?.root.window?.windowController as? WorkspaceWindowController)?.showHistory(nil)
        }
        bar.onReformat = { [weak self] in self?.reformatSQL(nil) }
        bar.onResultsToggle = { [weak self] shown in
            guard let self else { return }
            self.lower.isHidden = !shown
            self.mainSplit.adjustSubviews()
        }
        editor.textView.contextMenuLeading = { [weak self] in self?.editorContextMenuItems() ?? [] }
        bar.onExplain = { [weak self] in self?.explain(analyze: false) }
        bar.onExplainAnalyze = { [weak self] in self?.explain(analyze: true) }
        bar.onTxMode = { [weak self] manual in Task { await self?.setManual(manual) } }
        bar.onCommit = { [weak self] in Task { await self?.endTransaction(commit: true) } }
        bar.onRollback = { [weak self] in Task { await self?.endTransaction(commit: false) } }
        bar.onDatabase = { [weak self] name in self?.chooseDatabase(name) }
        bar.onExport = { [weak self] view in self?.showExportMenu(from: view) }
        strip.onSelect = { [weak self] tab in
            switch tab {
            case .output: self?.showOutput()
            case .item(let i): self?.showResult(i)
            }
        }
        infoBar.onDetails = { [weak self] view in
            guard let self, self.selectedIndex < self.items.count else { return }
            ResultInfoPopover.show(self.items[self.selectedIndex], relativeTo: view)
        }
        infoBar.onWarnings = { [weak self] in
            guard let self, self.selectedIndex < self.itemOutputIndex.count else { return }
            self.showOutput(entry: self.itemOutputIndex[self.selectedIndex])
        }
        wireResultChrome()
        banner.onExport = { [weak self] in self?.exportResults(nil) }

        let center = NotificationCenter.default
        let session = context.session
        observers.append(center.addObserver(forName: .dataArmSessionReconnected, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? Session) === session else { return }
                self.runner.dropConnection()
            }
        })
        observers.append(center.addObserver(forName: .dataArmSavedQueriesDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStar() }
        })
        observers.append(center.addObserver(forName: .dataArmConnectionPhaseDidChange, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isPending, (note.object as? UUID) == self.context.profile.id else { return }
                self.showConnectionPhase()
            }
        })
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { self?.handleKey(e) == true }
            return handled ? nil : event
        }
    }

    private func unwire() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// ⌃Tab, ⌘D, ⌃⌘H, ⌘L and Esc (from the results). Only while this tab is on screen in the key window.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window = root.window, event.window === window, window.isKeyWindow else { return false }
        if let sheet = window.attachedSheet, sheet.isVisible { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let responder = window.firstResponder as? NSView
        // Typing in a text field elsewhere (the sidebars' search or rename fields) is not ours.
        let inOtherField = responder.map { $0 is NSText && !$0.isDescendant(of: root) } ?? false
        switch (event.keyCode, flags) {
        case (48, [.control]), (48, [.control, .shift]):
            let tabs = ResultTabNaming.entries(for: items, meta: meta).map(\.tab)
            guard tabs.count > 1, let at = tabs.firstIndex(of: selectedTab) else { return false }
            let step = flags.contains(.shift) ? -1 : 1
            switch tabs[(at + step + tabs.count) % tabs.count] {
            case .output: showOutput()
            case .item(let i): showResult(i)
            }
            return true
        case (53, []):
            guard let responder, responder.isDescendant(of: grid) else { return false }
            if grid.selection.isSingleCell || grid.selection.isEmpty {
                editor.focus()
                return true
            }
            return false
        default: break
        }
        if inOtherField { return false }
        if flags == .command && key == "f", let responder,
           responder.isDescendant(of: grid) || responder.isDescendant(of: filterStrip) {
            showResultSearch()
            return true
        }
        if flags == .command && key == "r", !toolbar.isHidden, let responder,
           responder.isDescendant(of: grid) || responder.isDescendant(of: filterStrip) || responder.isDescendant(of: toolbar) {
            reloadResult()
            return true
        }
        if flags == .command && key == "d" { toggleFavourite(); return true }
        if flags == [.command, .option], event.keyCode == 36 || event.keyCode == 76 { explain(analyze: false); return true }
        if flags == [.command, .option], key == "o" { focusOutput(); return true }
        if flags == .command && key == "l" { editor.focus(); return true }
        return false
    }

    // MARK: Typing

    /// Main-thread time this tab adds to each keystroke (text and caret hooks), in ms. The self-test reads it.
    private(set) var hookMillis: [Double] = []

    private func textChanged() {
        let t0 = CFAbsoluteTimeGetCurrent()
        marker.textDidChange()
        saveDirty = true
        scheduleSave()
        refreshStar()
        noteHook(t0)
    }

    private func cursorMoved() {
        let t0 = CFAbsoluteTimeGetCurrent()
        marker.cursorMoved()
        refreshStar()
        noteHook(t0)
    }

    private func noteHook(_ t0: CFAbsoluteTime) {
        if hookMillis.count >= 2_000 { hookMillis.removeFirst(1_000) }
        hookMillis.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    func resetHookTimes() { hookMillis = [] }

    // MARK: Running

    /// The statements a scope means right now. Ranges are in the editor's text.
    func statements(for scope: QueryScope) -> [SQLStatement] {
        let sel = editor.selectedRange
        switch scope {
        case .current:
            if sel.length > 0 { return QueryScript.statements(inSelection: editor.selectedText, at: sel.location) }
            return editor.currentStatement.map { [$0] } ?? []
        case .selection:
            if sel.length > 0 { return QueryScript.statements(inSelection: editor.selectedText, at: sel.location) }
            return editor.allStatements
        case .all:
            return editor.allStatements
        }
    }

    func run(_ scope: QueryScope) {
        guard !isPending, !runner.isRunning, confirmAlert == nil else { NSSound.beep(); return }
        let statements = statements(for: scope)
        guard !statements.isEmpty else { NSSound.beep(); return }
        let cache = self.cache
        let runner = self.runner
        let verdict = QuerySafety.evaluate(statements, profile: context.profile) { db, table in
            cache.summary(of: table, in: db ?? runner.database)?.estimatedRows
        }
        switch verdict {
        case .blocked(let bad):
            showBlocked(statements, bad)
        case .confirm(let risky):
            // No window means no way to ask, so nothing is sent.
            guard let window = root.window else { NSSound.beep(); return }
            confirmAlert = QueryRiskConfirm.present(risky, total: statements.count, profile: context.profile, on: window) { [weak self] ok in
                guard let self else { return }
                self.confirmAlert = nil
                if ok { self.start(statements, askedBy: .person) }
            }
        case .allowed:
            start(statements, askedBy: .person)
        }
    }

    /// Sends the statements. Safety checks have passed (the runner checks read-only again).
    /// `askedBy` is `.person` only for Run. Reload and Explain pass `.dataarm`: they must never change data.
    func start(_ statements: [SQLStatement], title: String? = nil, replacing index: Int? = nil,
               askedBy: AskedBy = .dataarm) {
        snapshotForRun()
        replacing = index
        if !stored { Task { await saveNow() } }
        editor.setMarks([], source: SyntaxMarker.Source.run)
        runStart = .now
        bar.setRunning(true)
        bar.setElapsed("0.0 s")
        bar.setInfo(statements.count > 1 ? "Statement 1 of \(statements.count)" : "Running…")
        context.setStatusMessage(statements.count > 1 ? "Running 1 of \(statements.count)…" : "Running…")
        // A reload keeps the old rows on screen until the new ones are there.
        awaitingFirstResult = index == nil
        runTimer?.invalidate()
        refreshToolbar()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        runTimer = timer
        // Old results stay up for 150 ms, so a quick query never flashes an empty "Running" screen.
        let token = runStart
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.runner.isRunning, self.runStart == token else { return }
                // One spinner: in the results area while it is empty, else next to the elapsed time.
                if self.awaitingFirstResult { self.showRunningPlaceholder() } else { self.bar.showSpinner() }
            }
        }
        let epoch = marker.editEpoch
        runTask = Task { [weak self] in
            guard let self else { return QueryRunReport() }
            let report = await self.runner.run(statements, title: title, askedBy: askedBy) { item in
                if self.awaitingFirstResult {
                    self.awaitingFirstResult = false
                    self.clearItems()
                }
                self.received(item)
            }
            self.finished(report, statements: statements, epoch: epoch)
            return report
        }
    }

    private func tick() {
        bar.setElapsed(QueryFormat.duration(seconds: QueryFormat.seconds(ContinuousClock.now - runStart)))
    }

    func cancelRun() {
        guard runner.isRunning else { NSSound.beep(); return }
        runner.cancel()
        bar.setInfo("Stopping…")
    }

    private func received(_ item: QueryResultItem) {
        if let at = replacing {
            receivedReplacement(item, at: at)
            return
        }
        items.append(item)
        meta.append(ResultMeta())
        output.append(output.entry(for: item))
        itemOutputIndex.append(output.entries.count - 1)
        refreshTransaction()
        if item.total > 1, item.number < item.total {
            if ContinuousClock.now - runStart > .milliseconds(150) { bar.showSpinner() }
            bar.setInfo("Statement \(item.number + 1) of \(item.total)")
            context.setStatusMessage("Running \(item.number + 1) of \(item.total)…")
        }
        if case .rows = item.outcome {
            reloadTabs(selecting: .item(items.count - 1))
            showResult(items.count - 1, status: false)
        } else {
            // A result of this run that is on screen stays; writes and errors go to Output.
            if case .item(let i) = selectedTab, i < items.count - 1 {
                reloadTabs(selecting: selectedTab)
            } else {
                reloadTabs(selecting: .output)
                showOutput()
            }
        }
    }

    private func reloadTabs(selecting tab: ResultTab) {
        strip.reload(ResultTabNaming.entries(for: items, meta: meta), selected: tab)
        strip.isHidden = false
    }

    private func finished(_ report: QueryRunReport, statements: [SQLStatement], epoch: Int) {
        runTimer?.invalidate()
        // The tab was closed while this ran; nobody is looking.
        if isClosed { return }
        runTimer = nil
        bar.setRunning(false)
        bar.setElapsed(QueryFormat.duration(report.elapsed))
        lastReport = report
        refreshTransaction()
        if replacing != nil {
            finishedReplacement(report, statements: statements)
            return
        }
        refreshToolbar()
        loadClassicExplain()
        // Pinned results of earlier runs sit before this run's results.
        let base = items.count - report.items.count
        if let e = report.connectError {
            output.append(OutputEntry(time: Date(), kind: .error, statement: statements.first, summary: e.message))
        } else if report.items.isEmpty, report.cancelled {
            output.append(OutputEntry(time: Date(), kind: .cancelled, statement: statements.first, summary: "Cancelled before it was sent."))
        }
        if !report.blocked.isEmpty {
            showBlocked(statements, report.blocked)
            return
        }
        if report.connectError != nil || (report.items.isEmpty && report.cancelled) {
            clearItems()
            reloadTabs(selecting: .output)
            showOutput()
            context.setStatusMessage(report.connectError != nil ? "Not connected" : "Cancelled")
            return
        }
        if let failed = report.failedAt, base + failed < items.count {
            let f = base + failed
            reloadTabs(selecting: .output)
            showOutput(entry: itemOutputIndex[f])
            context.setStatusMessage(report.failureLine ?? ResultInfo.summary(items[f]))
            bar.setInfo(report.failureLine ?? "Failed")
        } else if !report.cancelled, let lastRows = items.lastIndex(where: { if case .rows = $0.outcome { return true } else { return false } }) {
            reloadTabs(selecting: .item(lastRows))
            showResult(lastRows)
        } else {
            reloadTabs(selecting: .output)
            showOutput()
            if let last = items.last {
                context.setStatusMessage(ResultInfo.summary(last))
                bar.setInfo(items.count > 1 ? "\(items.count) statements" : ResultInfo.line(last))
            }
        }
        if let failed = report.failedAt, base + failed < items.count, case .failed(let e) = items[base + failed].outcome {
            let item = items[base + failed]
            Task { await self.markRunError(item, error: e) }
        }
        if let db = report.newDatabase {
            bar.setDatabase(db)
            Task { await saveNow() }
            cache.ensureLoaded(db)
            context.selectDatabase(db)
            marker.scheduleServerCheck(after: .milliseconds(50))
        }
        if report.changedSchema {
            cache.invalidate()
            marker.schemaChanged()
            // The sidebar and the database list follow. A USE already made the workspace reload.
            if report.newDatabase == nil { root.window?.windowController?.tryToPerform(#selector(DataArmWorkspaceCommands.reloadSchema(_:)), with: nil) }
        }
    }

    // MARK: Results

    private func showEmpty() {
        clearItems()
        gridSource = nil
        strip.isHidden = true
        showMessageOnly(.empty, title: "Run a statement to see results here")
    }

    /// Drops the results of the last run. Pinned ones stay, in their order.
    private func clearItems() {
        let keep = items.indices.filter { i in
            if case .rows = items[i].outcome { return meta[i].pinned } else { return false }
        }
        items = keep.map { items[$0] }
        itemOutputIndex = keep.map { itemOutputIndex[$0] }
        meta = keep.map { meta[$0] }
        selectedTab = .output
    }

    private func showRunningPlaceholder() {
        banner.isHidden = true
        resultNotes.isHidden = true
        showMessageOnly(.running, title: "Running…")
    }

    /// The Output tab, scrolled to `entry` (else to the newest line).
    func showOutput(entry: Int? = nil) {
        selectedTab = .output
        strip.select(.output)
        if strip.isHidden, !output.entries.isEmpty { reloadTabs(selecting: .output) }
        grid.isHidden = true
        chart.isHidden = true
        planView.isHidden = true
        message.isHidden = true
        banner.isHidden = true
        resultNotes.isHidden = true
        infoBar.isHidden = true
        toolbar.isHidden = true
        resetFilterStrip()
        outputView.isHidden = false
        if let entry { outputView.reveal(entry: entry) } else { outputView.scrollToEnd() }
    }

    /// ⌥⌘O.
    func focusOutput() {
        showOutput()
        root.window?.makeFirstResponder(outputView.textView)
    }

    /// A click on a statement line in Output selects it in the editor.
    private func selectInEditor(_ st: SQLStatement) {
        guard let at = relocate(st) else { NSSound.beep(); return }
        editor.selectedRange = NSRange(location: at, length: (st.text as NSString).length)
        editor.textView.scrollRangeToVisible(editor.selectedRange)
        editor.focus()
    }

    private func showMessageOnly(_ style: QueryMessageView.Style, title: String, message m: String? = nil,
                                 detail: String? = nil, sql: String? = nil) {
        grid.isHidden = true
        chart.isHidden = true
        planView.isHidden = true
        grid.dataSource = nil
        gridSource = nil
        resetFilterStrip()
        outputView.isHidden = true
        infoBar.isHidden = true
        toolbar.isHidden = true
        message.isHidden = false
        banner.isHidden = true
        resultNotes.isHidden = true
        message.show(style, title: title, message: m, detail: detail, sql: sql)
    }

    func showResult(_ index: Int, status: Bool = true) {
        guard index >= 0, index < items.count else { return }
        selectedIndex = index
        let item = items[index]
        switch item.outcome {
        case .rows(let r):
            let t0 = ContinuousClock.now
            selectedTab = .item(index)
            strip.select(.item(index))
            outputView.isHidden = true
            planView.isHidden = true
            let src = ResultGridSource(result: r)
            gridSource = src
            resetFilterStrip()
            grid.dataSource = src
            grid.setSort(column: nil, ascending: true)
            grid.reloadData()
            grid.isHidden = false
            message.isHidden = true
            banner.isHidden = !r.hitRowLimit
            if r.hitRowLimit { banner.show(limit: QueryRunner.rowLimit) }
            resultNotes.show(item.notes)
            grid.emptyMessage = emptyMessage(for: item, src: src)
            let rows = r.hitRowLimit ? "First \(QueryFormat.count(r.rows.count)) rows" : QueryFormat.rows(r.rows.count)
            bar.setInfo("\(rows) · \(QueryFormat.duration(r.duration))")
            if status {
                context.setStatusMessage(r.rows.isEmpty ? ResultInfo.emptyLine(item, connection: context.profile.name)
                                                        : "\(QueryFormat.rows(r.rows.count)) · \(QueryFormat.duration(r.duration))")
            }
            if items[index].clientTime == nil { items[index].clientTime = ContinuousClock.now - t0 }
            infoBar.show(items[index])
            infoBar.isHidden = false
            toolbar.isHidden = false
            applyViewMode()
            showPlanIfNeeded(index, r)
        default:
            showOutput(entry: index < itemOutputIndex.count ? itemOutputIndex[index] : nil)
            bar.setInfo(ResultInfo.line(item))
            if status { context.setStatusMessage(ResultInfo.summary(item)) }
        }
    }

    private func showBlocked(_ statements: [SQLStatement], _ bad: [Int]) {
        for i in bad {
            output.append(OutputEntry(time: Date(), kind: .blocked, statement: statements[i],
                                      summary: blockedSummary))
        }
        clearItems()
        reloadTabs(selecting: .output)
        showOutput()
        let which = bad.count == 1 ? "Statement \(bad[0] + 1) can" : "Statements \(bad.map { "\($0 + 1)" }.joined(separator: ", ")) can"
        _ = which
        editor.setMarks([], source: SyntaxMarker.Source.run)
        for i in bad {
            editor.markError(in: statements[i].range, message: context.writeAfterReconnect ? blockedSummary : "Read-only connection: this statement can change data, so it was not sent.",
                             reveal: i == bad[0], source: SyntaxMarker.Source.run)
        }
        bar.setInfo("Nothing sent")
        context.setStatusMessage(context.writeAfterReconnect ? ReadOnlyWording.reconnectForWrite : "Read-only connection. Nothing was sent.")
    }

    /// Puts the error mark where the server says, or under the whole statement.
    private func markRunError(_ item: QueryResultItem, error e: DataArmError) async {
        guard var at = relocate(item.statement) else { return }
        var st = item.statement
        st.range.location = at
        st.endOffset += at - item.statement.range.location
        var range = st.range
        let text: String
        if case .server(let code, _, let m) = e { text = "Error \(code): \(m)" } else { text = e.message }
        if case .server(let code, _, _) = e, [1064, 1146, 1049, 1054, 1052, 1305].contains(code),
           let issue = await marker.locate(st, database: item.database) {
            // The text may have moved while we asked.
            guard let again = relocate(item.statement), again == at else { return }
            at = again
            range = issue.range
        }
        editor.markError(in: range, message: text, reveal: true, source: SyntaxMarker.Source.run)
    }

    /// Where `statement` is now: same place if the text there is unchanged, else the nearest exact copy.
    private func relocate(_ statement: SQLStatement) -> Int? {
        guard let ns = editor.textView.textStorage?.mutableString else { return nil }
        let r = statement.range
        if r.upperBound <= ns.length, ns.substring(with: r) == statement.text { return r.location }
        let lo = max(0, r.location - 20_000)
        let hi = min(ns.length, r.upperBound + 20_000)
        let found = ns.range(of: statement.text, options: [], range: NSRange(location: lo, length: hi - lo))
        return found.location == NSNotFound ? nil : found.location
    }

    // MARK: Grid

    func grid(_ grid: GridView, didClickHeaderOf column: Int) {
        guard let src = gridSource else { return }
        // Ascending, descending, back to the server's order.
        if src.spec.sortColumn != column {
            src.spec.sortColumn = column
            src.spec.sortAscending = true
        } else if src.spec.sortAscending {
            src.spec.sortAscending = false
        } else {
            src.spec.sortColumn = nil
            src.spec.sortAscending = true
        }
        applyResultView(src)
    }

    // MARK: Filter, search and sort of the loaded rows

    func gridColumnFeatures(_ grid: GridView) -> GridColumnFeatures { [.sort, .filter, .topValues] }

    func grid(_ grid: GridView, filterFor column: Int) -> GridColumnFilter? { gridSource?.spec.filters[column] }

    func grid(_ grid: GridView, applyFilter filter: GridColumnFilter, forColumn column: Int) {
        guard let src = gridSource else { return }
        src.spec.filters[column] = filter
        applyResultView(src)
    }

    func grid(_ grid: GridView, clearFilterForColumn column: Int) { removeColumnFilter(column) }

    func grid(_ grid: GridView, requestSort ascending: Bool?, column: Int, additive: Bool) {
        guard let src = gridSource else { return }
        src.spec.sortColumn = ascending == nil ? nil : column
        src.spec.sortAscending = ascending ?? true
        applyResultView(src)
    }

    func grid(_ grid: GridView, topValuesFor column: Int) async -> [GridTopValue]? {
        guard let src = gridSource else { return nil }
        let rows = src.result.rows, kinds = src.kinds, spec = src.spec
        let work = Task.detached(priority: .userInitiated) {
            ResultFiltering.topValues(rows: rows, kinds: kinds, spec: spec, column: column)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    func gridColumnLayoutDidChange(_ grid: GridView) {
        // A hidden column drops out of the search.
        guard let src = gridSource, !src.spec.search.isEmpty, src.spec.searchColumns != grid.columnOrder else { return }
        applyResultView(src)
    }

    private func removeColumnFilter(_ column: Int) {
        guard let src = gridSource else { return }
        src.spec.filters[column] = nil
        applyResultView(src)
    }

    private func clearResultFilters() {
        guard let src = gridSource else { return }
        src.spec.filters = [:]
        src.spec.search = ""
        filterStrip.searchText = ""
        applyResultView(src)
    }

    private func searchChanged(_ text: String) {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            // Wait for a pause in typing; one pass over 50,000 rows per keystroke would be wasted work.
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, let src = self.gridSource else { return }
            src.spec.search = text
            self.applyResultView(src)
        }
    }

    private func searchDone() {
        if filterStrip.searchText.isEmpty, gridSource?.spec.filters.isEmpty ?? true {
            stripPinned = false
            updateFilterStrip()
        }
        root.window?.makeFirstResponder(grid.table)
    }

    /// ⌘F with the results focused: show the search box.
    func showResultSearch() {
        guard gridSource != nil, !grid.isHidden else { return NSSound.beep() }
        stripPinned = true
        filterStrip.isHidden = false
        filterStrip.focusSearch()
    }

    private func resetFilterStrip() {
        searchTask?.cancel()
        stripPinned = false
        filterStrip.searchText = ""
        filterStrip.set(chips: [], note: nil)
        filterStrip.isHidden = true
    }

    /// Work out the shown rows for `src.spec` off the main thread, then show them. A newer change wins.
    private func applyResultView(_ src: ResultGridSource) {
        src.spec.searchColumns = grid.columnOrder
        sortTask?.cancel()
        let rows = src.result.rows, kinds = src.kinds, spec = src.spec
        sortTask = Task { [weak self] in
            let order = await Task.detached(priority: .userInitiated) {
                ResultFiltering.order(rows: rows, kinds: kinds, spec: spec)
            }.value
            guard let self, !Task.isCancelled, self.gridSource === src, src.spec == spec else { return }
            src.order = order
            self.grid.setSort(column: spec.sortColumn, ascending: spec.sortAscending)
            self.grid.reloadData()
            if self.selectedIndex < self.items.count { self.grid.emptyMessage = self.emptyMessage(for: self.items[self.selectedIndex], src: src) }
            self.updateFilterStrip()
        }
    }

    /// What the middle of an empty grid says. An empty result is "0 rows" with where it ran and how long it took;
    /// a filter that hides every row says so instead.
    private func emptyMessage(for item: QueryResultItem, src: ResultGridSource) -> String {
        if src.spec.isFiltering, !src.result.rows.isEmpty { return "No rows match the filter" }
        return ResultInfo.emptyResult(item, connection: context.profile.name)
    }

    private func updateFilterStrip() {
        guard let src = gridSource else { return resetFilterStrip() }
        let chips = src.spec.filters.sorted { $0.key < $1.key }.compactMap { column, filter -> GridFilterStrip.Chip? in
            guard column < src.result.columns.count else { return nil }
            return .init(id: column, title: filter.summary(column: src.result.columns[column].name))
        }
        let total = src.result.rows.count
        let note = src.spec.isFiltering
            ? "\(QueryFormat.count(src.gridRowCount)) of \(QueryFormat.count(total)) \(total == 1 ? "row" : "rows")" : nil
        filterStrip.set(chips: chips, note: note)
        filterStrip.isHidden = !(stripPinned || src.spec.isFiltering)
    }

    /// The sort in flight, for the self-test.
    var pendingSort: Task<Void, Never>? { sortTask }

    static let copyFormats = ["CSV", "CSV with Header", "TSV with Header", "JSON", "JSON Lines", "SQL INSERT", "Markdown"]

    func gridCopyFormats(_ grid: GridView) -> [String] { Self.copyFormats }

    func grid(_ grid: GridView, copy range: GridRange, as format: String) {
        guard let src = gridSource else { return }
        let (cols, rows) = src.slice(range)
        let f: ClipboardFormat
        var header = false
        switch format {
        case "CSV": f = .csv
        case "CSV with Header": f = .csv; header = true
        case "TSV with Header": f = .tsv; header = true
        case "JSON": f = .json
        case "JSON Lines": f = .jsonLines
        case "SQL INSERT": f = .sql(table: ResultNaming.name(of: src.result))
        default: f = .markdown
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(f.render(columns: cols, rows: rows, includeHeader: header), forType: .string)
    }


    // MARK: Result toolbar, tabs and copy

    private func wireResultChrome() {
        strip.onClose = { [weak self] tab in if case .item(let i) = tab { self?.closeResult(i) } }
        strip.onTogglePin = { [weak self] tab in if case .item(let i) = tab { self?.togglePin(i) } }
        strip.onCloseOthers = { [weak self] tab in if case .item(let i) = tab { self?.closeOthers(keeping: i) } }
        strip.onCloseUnpinned = { [weak self] in self?.closeUnpinned() }
        strip.onRename = { [weak self] tab in if case .item(let i) = tab { self?.askRename(i) } }
        toolbar.onShowChart = { [weak self] on in self?.setChart(on) }
        toolbar.onReload = { [weak self] in self?.reloadResult() }
        toolbar.onHistory = { [weak self] in
            (self?.root.window?.windowController as? WorkspaceWindowController)?.showHistory(nil)
        }
        toolbar.onStop = { [weak self] in self?.cancelRun() }
        toolbar.onDDL = { [weak self] in self?.showDDL() }
        toolbar.onPin = { [weak self] in if let self, let shown = self.shownResult { self.togglePin(shown.index) } }
        toolbar.onFind = { [weak self] in self?.showResultSearch() }
        toolbar.onAddToMetrics = { [weak self] view in self?.addToMetrics(from: view) }
        toolbar.onExport = { [weak self] view in self?.showExportMenu(from: view) }
        toolbar.onCopy = { [weak self] in self?.copyAllRows() }
        toolbar.makeFormatExtras = { [weak self] in self?.formatExtras() ?? [] }
        toolbar.makeViewMenu = { [weak self] in self?.viewMenu() ?? NSMenu() }
        toolbar.makeSettingsMenu = { [weak self] in self?.settingsMenu() ?? NSMenu() }
        toolbar.formatButton.title = TableCopyFormat.saved.rawValue
    }

    /// The result on screen, when a result (not Output or a message) is.
    var shownResult: (index: Int, result: StatementResult)? {
        guard !isShowingOutput, case .item(let i) = selectedTab, i < items.count,
              case .rows(let r) = items[i].outcome else { return nil }
        return (i, r)
    }

    private func isRows(_ i: Int) -> Bool {
        guard i >= 0, i < items.count, case .rows = items[i].outcome else { return false }
        return true
    }

    private func rowIndices() -> [Int] { items.indices.filter(isRows) }

    /// Every item has its Output line and its meta, for tests.
    var itemOutputCountMatches: Bool { itemOutputIndex.count == items.count && meta.count == items.count }

    /// Why Reload is off for result `i`, or nil when it can run.
    func reloadBlockReason(_ i: Int) -> String? {
        if isPending { return "The console is not connected." }
        if runner.isRunning { return "A statement is running. Stop it first." }
        if confirmAlert != nil { return "A question about a statement is open." }
        if !isRows(i) { return "This tab has no statement to run." }
        return nil
    }

    func refreshToolbar() {
        toolbar.formatButton.title = TableCopyFormat.saved.rawValue
        guard let shown = shownResult else { return }
        var s = ResultToolbarView.State()
        s.chartMode = meta[shown.index].showsChart
        let why = reloadBlockReason(shown.index)
        s.canReload = why == nil
        s.reloadWhy = why
        s.running = runner.isRunning && replacing == shown.index
        if let t = ResultTabNaming.sourceTable(of: shown.result) {
            cache.ensureLoaded(t.database)
            if cache.summary(of: t.table, in: t.database) != nil {
                s.canShowDDL = true
            } else {
                s.ddlWhy = "\(t.table) is not in the schema list yet."
            }
        } else {
            s.ddlWhy = "The result does not come from a single table."
        }
        s.pinned = meta[shown.index].pinned
        s.hasRows = !shown.result.rows.isEmpty
        s.canExport = gridSource != nil
        s.exportTip = shown.result.hitRowLimit
            ? "Export to File… (the whole result runs again, without the row limit) (⇧⌘E)" : "Export to File… (⇧⌘E)"
        toolbar.update(s)
    }

    // Table or chart

    func setChart(_ on: Bool) {
        guard let shown = shownResult, meta[shown.index].showsChart != on else { return }
        meta[shown.index].showsChart = on
        applyViewMode()
    }

    /// The grid or the chart, as chosen for the result on screen. The grid keeps its sort and filter meanwhile.
    private func applyViewMode() {
        guard let shown = shownResult else { return }
        let on = meta[shown.index].showsChart
        grid.isHidden = on
        chart.isHidden = !on
        if on {
            chart.setResult(columns: shown.result.columns, rows: shown.result.rows)
            filterStrip.isHidden = true
        } else {
            updateFilterStrip()
        }
        refreshToolbar()
    }

    private func addToMetrics(from view: NSView) {
        guard let shown = shownResult else { return }
        MetricsQuickAdd.addWidget(sql: items[shown.index].statement.text, title: ResultNaming.name(of: shown.result),
                                  context: context, relativeTo: view)
    }

    private func showDDL() {
        guard let shown = shownResult, let t = ResultTabNaming.sourceTable(of: shown.result),
              let summary = cache.summary(of: t.table, in: t.database) else { return NSSound.beep() }
        context.showStructure(of: summary)
    }

    // Pin, close, rename

    func togglePin(_ i: Int) {
        guard isRows(i) else { return }
        meta[i].pinned.toggle()
        reloadTabs(selecting: selectedTab)
        refreshToolbar()
    }

    func renameResult(_ i: Int, to name: String?) {
        guard isRows(i) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        meta[i].customTitle = trimmed.isEmpty ? nil : trimmed
        reloadTabs(selecting: selectedTab)
    }

    private func askRename(_ i: Int) {
        guard let window = root.window, isRows(i),
              let current = ResultTabNaming.entries(for: items, meta: meta).first(where: { $0.tab == .item(i) })?.title else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = current
        let alert = NSAlert()
        alert.messageText = "Rename Result"
        alert.informativeText = "Leave it empty to use the table name again."
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated { self?.renameResult(i, to: field.stringValue) }
        }
        alert.window.initialFirstResponder = field
    }

    func closeResult(_ i: Int) {
        guard replacing == nil, isRows(i) else { return NSSound.beep() }
        removeResults([i])
    }

    func closeOthers(keeping i: Int) {
        guard replacing == nil, isRows(i) else { return NSSound.beep() }
        // Pinned tabs are left alone, as pins are in an editor.
        removeResults(Set(rowIndices().filter { $0 != i && !meta[$0].pinned }))
    }

    func closeUnpinned() {
        guard replacing == nil else { return NSSound.beep() }
        removeResults(Set(rowIndices().filter { !meta[$0].pinned }))
    }

    /// Takes results out of the console and frees their rows. The tab on screen stays when it is not one of them.
    private func removeResults(_ doomed: Set<Int>) {
        guard !doomed.isEmpty else { return }
        let was: Int? = { if case .item(let s) = selectedTab { return s } else { return nil } }()
        let keep = items.indices.filter { !doomed.contains($0) }
        items = keep.map { items[$0] }
        meta = keep.map { meta[$0] }
        itemOutputIndex = keep.map { itemOutputIndex[$0] }
        var target = ResultTab.output
        if let was {
            if !doomed.contains(was), let n = keep.firstIndex(of: was) {
                target = .item(n)
            } else {
                let rows = items.indices.filter(isRows)
                if let n = rows.last(where: { keep[$0] < was }) ?? rows.first(where: { keep[$0] > was }) { target = .item(n) }
            }
        }
        if case .item(let n) = target, !doomed.contains(was ?? -1) {
            selectedTab = target
            selectedIndex = n
            reloadTabs(selecting: target)
            refreshToolbar()
            return
        }
        // The shown result is gone: let go of its rows before showing the next one.
        gridSource = nil
        grid.dataSource = nil
        chart.setResult(columns: [], rows: [])
        reloadTabs(selecting: target)
        switch target {
        case .output: showOutput()
        case .item(let n): showResult(n, status: false)
        }
    }

    // MARK: Reload

    /// Runs this result's statement again on the console's connection, through the same checks as a run, and puts
    /// the new rows in the same tab.
    func reloadResult(_ index: Int? = nil) {
        let i = index ?? shownResult?.index ?? selectedIndex
        guard reloadBlockReason(i) == nil else { return NSSound.beep() }
        let st = items[i].statement
        let title = items[i].title
        let cache = self.cache
        let runner = self.runner
        switch QuerySafety.evaluate([st], profile: context.profile, rowEstimate: { db, table in
            cache.summary(of: table, in: db ?? runner.database)?.estimatedRows
        }) {
        case .blocked:
            output.append(OutputEntry(time: Date(), kind: .blocked, statement: st,
                                      summary: blockedSummary))
            context.setStatusMessage(context.writeAfterReconnect ? ReadOnlyWording.reconnectForWrite : "Read-only connection. Nothing was sent.")
            showOutput(entry: output.entries.count - 1)
        case .confirm(let risky):
            guard let window = root.window else { return NSSound.beep() }
            confirmAlert = QueryRiskConfirm.present(risky, total: 1, profile: context.profile, on: window) { [weak self] ok in
                guard let self else { return }
                self.confirmAlert = nil
                if ok { self.start([st], title: title, replacing: i, askedBy: .dataarm) }
            }
        case .allowed:
            start([st], title: title, replacing: i, askedBy: .dataarm)
        }
    }

    private func receivedReplacement(_ item: QueryResultItem, at index: Int) {
        output.append(output.entry(for: item))
        let entry = output.entries.count - 1
        refreshTransaction()
        guard index < items.count else { return }
        let wasShowing = selectedTab == .item(index)
        if case .rows = item.outcome {
            var fresh = item
            fresh.title = items[index].title
            items[index] = fresh
            itemOutputIndex[index] = entry
            reloadTabs(selecting: selectedTab)
            if wasShowing { showResult(index) }
        } else {
            // An error or a statement without rows: the old rows stay, Output says what happened.
            reloadTabs(selecting: selectedTab)
            if wasShowing { showOutput(entry: entry) }
        }
    }

    private func finishedReplacement(_ report: QueryRunReport, statements: [SQLStatement]) {
        replacing = nil
        if let e = report.connectError {
            output.append(OutputEntry(time: Date(), kind: .error, statement: statements.first, summary: e.message))
            context.setStatusMessage("Not connected")
        } else if report.items.isEmpty, report.cancelled {
            output.append(OutputEntry(time: Date(), kind: .cancelled, statement: statements.first, summary: "Cancelled before it was sent."))
            context.setStatusMessage("Cancelled")
        } else if report.failedAt != nil, let line = report.items.last.map(ResultInfo.summary) {
            context.setStatusMessage(line)
        }
        refreshToolbar()
    }

    // MARK: Copy

    /// Above this many cells a copy says so in the status line while it works.
    static let largeCopyCells = 200_000

    /// ⌘C in the format the dropdown shows (`TableCopyFormat.saved`), the same text the table view makes. The
    /// cells are read here; the text is built off the main thread.
    func grid(_ grid: GridView, copy range: GridRange) -> Bool {
        copySelection(range, format: TableCopyFormat.saved)
        return true
    }

    func copySelection(_ range: GridRange, format: TableCopyFormat) {
        guard let src = gridSource else { return }
        let (cols, data) = src.slice(range)
        let numbers = range.rows.map { $0 + 1 }
        let options = TableCopyOptions.saved
        let name = ResultNaming.name(of: src.result)
        let count = range.rows.count
        if range.cellCount > Self.largeCopyCells {
            context.setStatusMessage("Copying \(range.cellCount.formatted()) cells…")
        }
        copyTask?.cancel()
        copyTask = Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                format.render(columns: cols, rows: data, table: name, options: options, rowNumbers: numbers)
            }.value
            guard let self, !Task.isCancelled else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self.lastCopyText = text
            let status = "Copied \(count.formatted()) \(count == 1 ? "row" : "rows") as \(format.rawValue)"
            self.lastCopyStatus = status
            self.context.setStatusMessage(status)
        }
    }

    /// The Copy to Clipboard button: every loaded row, as shown (filtered and sorted, hidden columns left out).
    func copyAllRows() {
        guard let src = gridSource, src.gridRowCount > 0 else { return NSSound.beep() }
        let shownColumns = grid.columnOrder
        let columns = shownColumns.isEmpty ? Array(0..<src.result.columns.count) : shownColumns
        copySelection(GridRange(rows: 0...(src.gridRowCount - 1), columns: columns, isWholeRows: true), format: TableCopyFormat.saved)
    }

    /// Waits for the copy in flight, for tests.
    func waitForCopy() async { await copyTask?.value }

    // MARK: Menus of the result toolbar

    /// The header options and "Configure CSV Formats…" under the format dropdown, as the table view has them.
    private func formatExtras() -> [NSMenuItem] {
        let options = TableCopyOptions.saved
        let column = NSMenuItem(title: "Add Column Header", action: #selector(toggleColumnHeader), keyEquivalent: "")
        column.state = options.addColumnHeader ? .on : .off
        column.toolTip = "Column names as the first line of TSV, CSV and Pipe. Markdown, JSON and SQL always have them."
        let row = NSMenuItem(title: "Add Row Header", action: #selector(toggleRowHeader), keyEquivalent: "")
        row.state = options.addRowHeader ? .on : .off
        let configure = NSMenuItem(title: "Configure CSV Formats…", action: #selector(configureFormats), keyEquivalent: "")
        for item in [column, row, configure] { item.target = self }
        return [column, row, .separator(), configure]
    }

    @objc private func toggleColumnHeader() { TableCopyOptions.saved.addColumnHeader.toggle() }
    @objc private func toggleRowHeader() { TableCopyOptions.saved.addRowHeader.toggle() }
    @objc private func configureFormats() { exportResults(nil) }

    func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View Options")
        menu.autoenablesItems = false
        func toggle(_ title: String, _ on: Bool, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        toggle("Row Numbers", Theme.Grid.showsRowNumbers, #selector(toggleRowNumbers))
        toggle("Zebra Stripes", Theme.Grid.zebraStripes, #selector(toggleZebra))
        toggle("Type Icons in Header", Theme.Grid.showsTypeIcons, #selector(toggleTypeIcons))
        menu.addItem(.separator())
        let columns = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
        columns.submenu = grid.columnsMenu()
        columns.isEnabled = gridSource != nil && !grid.columns.isEmpty
        menu.addItem(columns)
        menu.addItem(.separator())
        let reset = NSMenuItem(title: "Reset Sort and Filters", action: #selector(resetSortAndFilters), keyEquivalent: "")
        reset.target = self
        let active = gridSource.map { $0.spec.sortColumn != nil || $0.spec.isFiltering } ?? false
        reset.isEnabled = active
        if !active { reset.toolTip = "Nothing is sorted or filtered." }
        menu.addItem(reset)
        return menu
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu(title: "Result Settings")
        menu.autoenablesItems = false
        let head = NSMenuItem(title: "Row Limit (applies to the next run)", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        let presets = [1_000, 10_000, 50_000]
        for n in presets {
            let item = NSMenuItem(title: "\(QueryFormat.count(n)) rows", action: #selector(rowLimitChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            item.state = QuerySettings.rowLimit == n ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }
        let custom = QuerySettings.rowLimit
        let other = NSMenuItem(title: presets.contains(custom) ? "Custom…" : "Custom (\(QueryFormat.count(custom)))…",
                               action: #selector(customRowLimit), keyEquivalent: "")
        other.target = self
        other.state = presets.contains(custom) ? .off : .on
        other.indentationLevel = 1
        menu.addItem(other)
        menu.addItem(.separator())
        let nullHead = NSMenuItem(title: "NULL is shown as", action: nil, keyEquivalent: "")
        nullHead.isEnabled = false
        menu.addItem(nullHead)
        for (title, style) in [("<null>", Theme.Grid.NullStyle.angleBrackets), ("NULL", .italicWord)] {
            let item = NSMenuItem(title: title, action: #selector(nullStyleChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = style == .angleBrackets ? 0 : 1
            item.state = Theme.Grid.nullStyle == style ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let wrap = NSMenuItem(title: "Wrap Long Text in the Value Viewer", action: nil, keyEquivalent: "")
        wrap.isEnabled = false
        wrap.state = .on
        wrap.toolTip = "The value viewer always wraps long text; a switch for it is not built in the grid yet."
        menu.addItem(wrap)
        return menu
    }

    @objc private func toggleRowNumbers() { Theme.Grid.showsRowNumbers.toggle(); grid.themeSettingsChanged() }
    @objc private func toggleZebra() { Theme.Grid.zebraStripes.toggle(); grid.themeSettingsChanged() }
    @objc private func toggleTypeIcons() { Theme.Grid.showsTypeIcons.toggle(); grid.themeSettingsChanged() }

    @objc private func resetSortAndFilters() {
        guard let src = gridSource else { return }
        src.spec.filters = [:]
        src.spec.search = ""
        src.spec.sortColumn = nil
        src.spec.sortAscending = true
        filterStrip.searchText = ""
        applyResultView(src)
    }

    @objc private func rowLimitChosen(_ sender: NSMenuItem) { QuerySettings.rowLimit = sender.tag }

    @objc private func nullStyleChosen(_ sender: NSMenuItem) {
        Theme.Grid.nullStyle = sender.tag == 0 ? .angleBrackets : .italicWord
        grid.themeSettingsChanged()
    }

    @objc private func customRowLimit() {
        guard let window = root.window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        field.stringValue = String(QuerySettings.rowLimit)
        let alert = NSAlert()
        alert.messageText = "Row Limit"
        alert.informativeText = "A run stops reading after this many rows (at least 100). It applies to the next run."
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { r in
            guard r == .alertFirstButtonReturn, let n = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) else { return }
            MainActor.assumeIsolated { QuerySettings.rowLimit = max(100, n) }
        }
        alert.window.initialFirstResponder = field
    }

    // MARK: Export

    /// What can be exported from the result on screen, the default first: the whole result (run again, every row)
    /// when the row limit cut it short, else the loaded rows; then the others.
    func exportChoices() -> [ExportEntry.Choice] {
        guard !isShowingOutput, selectedIndex < items.count, case .rows(let r) = items[selectedIndex].outcome,
              let src = gridSource, src.result.sql == r.sql else { return [] }
        let item = items[selectedIndex]
        let name = ResultNaming.name(of: r)
        let all = Array(0..<r.columns.count)
        var loaded: [ExportEntry.Choice] = []
        let total = r.rows.count
        if src.spec.isFiltering || src.spec.sortColumn != nil {
            let shown = src.gridRowCount
            if shown > 0 {
                let (cols, rows) = src.slice(GridRange(rows: 0...(shown - 1), columns: all, isWholeRows: true))
                loaded.append(.init(title: "Loaded rows as shown (\(QueryFormat.count(shown)))", detail: "With the filters and sort on screen",
                                    kind: .rows(columns: cols, rows: rows, name: name)))
            }
            loaded.append(.init(title: "All loaded rows (\(QueryFormat.count(total)))", detail: "In the server's order, no filters",
                                kind: .rows(columns: r.columns, rows: r.rows, name: name)))
        } else {
            loaded.append(.init(title: "Loaded rows (\(QueryFormat.count(total)))", detail: "The rows already in DataArm",
                                kind: .rows(columns: r.columns, rows: r.rows, name: name)))
        }
        let whole = ExportEntry.Choice(title: "Whole result", detail: "Runs the query again and streams every row",
                                       kind: .query(sql: item.statement.text, name: name))
        var selected: [ExportEntry.Choice] = []
        let sel = grid.selection
        if !sel.isEmpty, !sel.isSingleCell, sel.rowRange.upperBound < src.gridRowCount {
            let (cols, rows) = src.slice(GridRange(rows: sel.rowRange, columns: all, isWholeRows: true))
            selected.append(.init(title: "Selected rows (\(QueryFormat.count(rows.count)))", detail: "Every column of the selected rows",
                                  kind: .rows(columns: cols, rows: rows, name: name)))
        }
        return r.hitRowLimit ? [whole] + loaded + selected : loaded + selected + [whole]
    }

    /// The Export buttons: a menu when there is more than one thing to export.
    func showExportMenu(from view: NSView) {
        let choices = exportChoices()
        guard choices.count > 1 else { return exportResults(nil) }
        let menu = NSMenu()
        for (i, c) in choices.enumerated() {
            let item = NSMenuItem(title: c.title + "…", action: #selector(exportChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.toolTip = c.detail
            menu.addItem(item)
        }
        lastExportMenu = menu
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY + 4), in: view)
    }

    /// The menu shown last, for screenshots.
    private(set) var lastExportMenu: NSMenu?

    @objc private func exportChosen(_ sender: NSMenuItem) { presentExport(first: sender.tag) }

    private func presentExport(first: Int) {
        var choices = exportChoices()
        guard first < choices.count, let window = root.window else { NSSound.beep(); return }
        choices.insert(choices.remove(at: first), at: 0)
        ExportEntry.present(on: window, choices: choices, context: context,
                            database: selectedIndex < items.count ? items[selectedIndex].database : runner.database)
    }

    func grid(_ grid: GridView, willShowMenu menu: NSMenu, forRow row: Int?, column: Int?) {
        let choices = exportChoices()
        guard !choices.isEmpty else { return }
        menu.addItem(.separator())
        if let i = choices.firstIndex(where: { $0.title.hasPrefix("Selected rows") }) {
            let item = NSMenuItem(title: "Export Selection…", action: #selector(exportChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            menu.addItem(item)
        }
        let item = NSMenuItem(title: "Export Result…", action: #selector(exportChosen(_:)), keyEquivalent: "")
        item.target = self
        item.tag = 0
        menu.addItem(item)
    }

    // MARK: Commands (menu and keys)

    @objc func runQuery(_ sender: Any?) { run(.current) }
    @objc func explainPlan(_ sender: Any?) { explain(analyze: false) }
    @objc func explainAnalyze(_ sender: Any?) { explain(analyze: true) }

    /// Top of the editor's right-click menu: Execute, Explain Plan and Explain Analyze for the selection, else the statement at the caret.
    func editorContextMenuItems() -> [NSMenuItem] {
        func item(_ title: String, _ sel: Selector, _ key: String, _ mods: NSEvent.ModifierFlags) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            return i
        }
        return [item("Execute", #selector(runQuery(_:)), "\r", .command),
                item("Explain Plan", #selector(explainPlan(_:)), "\r", [.command, .option]),
                item("Explain Analyze…", #selector(explainAnalyze(_:)), "", [])]
    }
    @objc func cancelQuery(_ sender: Any?) { cancelRun() }
    @objc func reformatSQL(_ sender: Any?) { reformatCode() }

    @objc func exportResults(_ sender: Any?) {
        guard !exportChoices().isEmpty else { NSSound.beep(); return }
        presentExport(first: 0)
    }

    /// ⌘R in a query tab: read the schema again (autocomplete, server marks, sidebar).
    @objc func refresh(_ sender: Any?) {
        cache.invalidate()
        marker.schemaChanged()
        root.window?.windowController?.tryToPerform(#selector(DataArmWorkspaceCommands.reloadSchema(_:)), with: sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(runQuery(_:)), #selector(explainPlan(_:)), #selector(explainAnalyze(_:)): return !runner.isRunning
        case #selector(cancelQuery(_:)): return runner.isRunning
        case #selector(exportResults(_:)):
            return !exportChoices().isEmpty
        default: return true
        }
    }

    // MARK: Favourites

    /// The selection if there is one, else the statement at the caret.
    func currentStatementOrSelection() -> String? {
        let sel = editor.selectedText
        if !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return sel }
        return editor.currentStatement?.text
    }

    private func refreshStar() {
        starTask?.cancel()
        starTask = Task { [weak self] in
            // After the editor's own background split has landed, so asking for the statement costs nothing.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            guard let sql = self.currentStatementOrSelection() else { self.bar.setStarred(false); return }
            let saved = (try? await QueryStores.savedQueries.isSaved(sql: sql, connectionID: self.context.profile.id)) ?? false
            guard !Task.isCancelled else { return }
            self.bar.setStarred(saved)
        }
    }

    /// ⌘D and the star.
    func toggleFavourite() {
        guard let sql = currentStatementOrSelection()?.trimmingCharacters(in: .whitespacesAndNewlines), !sql.isEmpty else {
            NSSound.beep()
            return
        }
        Task { await toggleFavourite(sql: sql, showPopover: true) }
    }

    @discardableResult
    func toggleFavourite(sql: String, showPopover: Bool) async -> Bool {
        let saved = QueryStores.savedQueries
        let added = (try? await saved.toggle(sql: sql, connectionID: context.profile.id, database: runner.database)) ?? false
        QuerySidePanel.postSavedChange()
        bar.setStarred(added)
        if added, showPopover, root.window != nil, let q = try? await saved.all().last {
            let folders = (try? await saved.folders()) ?? []
            FavouritePopover.show(q, folders: folders, connectionID: context.profile.id, saved: saved,
                                  relativeTo: bar.starButton) { [weak self] in self?.refreshStar() }
        }
        return added
    }

    /// Puts `sql` at the caret, replacing the selection, as one undoable edit.
    func insert(_ sql: String, favourite: SavedQuery?) {
        let range = editor.selectedRange
        let caret = range.location + (sql as NSString).length
        editor.textView.replace(range, with: sql, select: NSRange(location: caret, length: 0))
        editor.focus()
    }

    // MARK: Console

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            await self.saveNow()
        }
    }

    /// Writes the text, name and database to the store. The name never follows the text.
    func saveNow() async {
        saveDirty = false
        if forgotten { return }
        let store = QueryStores.consoles(for: context.profile.id)
        let text = editor.text
        let saved = await store.save(Scratchpad(id: scratchpadID, title: consoleName, text: text, savedQueryID: savedQueryID,
                                                order: padOrder, updatedAt: Date(), database: runner.database, renamed: renamed,
                                                isOpen: !isClosed, manualCommit: manualCommitSetting))
        stored = true
        syncedText = text
        // The store makes the name safe and unique; the tab shows what the file is really called.
        if saved.title != consoleName {
            consoleName = saved.title
            context.contentDidChange(self)
        }
        await store.snapshot(scratchpadID, text: text, reason: .edit)
        NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: context.profile.id)
    }

    /// Manual or Auto as chosen for this console; nil follows the connection's default.
    var manualCommitSetting: Bool? { manualChoice }

    /// The tree renamed it. `name` already ends in `.sql`.
    func setConsoleName(_ name: String) {
        consoleName = name
        renamed = true
        context.contentDidChange(self)
    }

    // MARK: Closing

    func tabWillClose() async -> Bool {
        if runner.hasChanges {
            switch await askAboutTransaction("The console is closing.") {
            case .cancel: return false
            case .commit: await endTransaction(commit: true)
            case .rollback: await endTransaction(commit: false)
            }
            // The commit failed: keep the tab, so nothing is lost silently.
            if runner.hasChanges { return false }
        }
        // Only what needs the person or is local. The connections are closed after the tab is gone (tabDidClose).
        saveTask?.cancel()
        if saveDirty { await saveNow() }
        runTimer?.invalidate()
        return true
    }

    /// The user closed this tab (not the window, not quitting). The console stays in the tree, closed, even when
    /// empty; only Delete removes it.
    func tabDidClose() {
        isClosed = true
        unwire()
        saveTask?.cancel()
        // A running query is abandoned: closing drops the socket. Nothing here waits for the network.
        let runner = self.runner
        let marker = self.marker
        Task {
            await runner.close()
            await marker?.close()
        }
        let store = QueryStores.consoles(for: context.profile.id)
        let id = scratchpadID
        let connection = context.profile.id
        let text = editor.text
        guard !forgotten else { return }
        Task {
            if await store.update(id, { $0.isOpen = false; $0.text = text }) == nil { await self.saveNow() }
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: connection)
        }
    }
}

/// The tab's root view. Focus given to it goes to the editor.
final class QueryRootView: NSView {
    weak var tab: QueryTab?
    var onLayout: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window?.firstResponder === self else { return }
                self.tab?.editor.focus()
            }
        }
        return true
    }

    override func layout() {
        super.layout()
        onLayout?()
    }
}
