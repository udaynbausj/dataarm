import AppKit
import DataArmCore

/// Red and amber marks while typing.
///
/// - Local check (no database) on every edit. Small scripts are checked right on the main thread, before the
///   next frame, so a mark never blinks; big ones on a background thread.
/// - Server check (`PREPARE`, never runs anything) 400 ms after typing stops, only for the statements on screen
///   and the one under the caret, on its own connection (never the one that runs queries).
@MainActor
final class SyntaxMarker {
    enum Source {
        static let run = 0
        static let local = 1
        static let server = 2
    }

    /// Scripts up to this many UTF-16 units are checked locally on the main thread (about 0.4 ms at the limit).
    /// Bigger ones are checked off the main thread once typing pauses: at 150 KB the check cost 1–1.5 ms a key.
    static let syncLocalLimit = 64_000
    nonisolated static let serverDelay: Duration = .milliseconds(400)

    private weak var editor: SQLEditorView?
    private let session: Session
    private let database: () -> String?

    private var checkConnection: QueryConnection?
    private var checker: ServerSyntaxChecker?
    private var opening: Task<ServerSyntaxChecker?, Never>?
    private var unavailableUntil: ContinuousClock.Instant?
    private var debounce: Task<Void, Never>?
    private var serverTask: Task<Void, Never>?
    private var localTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// Goes up on every edit. Results computed for an older text are thrown away.
    private(set) var editEpoch = 0
    private var localIssues: [SyntaxIssue] = []
    /// When the last server check landed. The self-test waits on it.
    private(set) var serverChecksDone = 0
    /// Time of the last local check on the main thread, for the typing numbers.
    private(set) var lastLocalMillis = 0.0

    init(editor: SQLEditorView, session: Session, database: @escaping () -> String?) {
        self.editor = editor
        self.session = session
        self.database = database
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .dataArmSessionReconnected, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? Session) === self.session else { return }
                self.dropChecker()
                self.scheduleServerCheck()
            }
        })
        observers.append(center.addObserver(forName: .schemaModelDidChange, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let model = note.object as? SchemaModel, model.session === self.session,
                      model.state == .loaded, note.userInfo?["database"] == nil else { return }
                self.schemaChanged()
            }
        })
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    var serverEnabled: Bool { QuerySettings.serverSyntaxCheck }

    // MARK: Triggers

    func textDidChange() {
        editEpoch += 1
        runLocalCheck()
        scheduleServerCheck()
    }

    func cursorMoved() { scheduleServerCheck() }

    /// New text loaded (draft restore, insert from history).
    func recheckAll() {
        editEpoch += 1
        runLocalCheck()
        scheduleServerCheck(after: .milliseconds(50))
    }

    /// DDL ran or the schema was reloaded: old answers about names may be wrong now.
    func schemaChanged() {
        let c = checker
        Task { await c?.clearCache() }
        scheduleServerCheck(after: .milliseconds(50))
    }

    func serverSettingChanged() {
        if serverEnabled {
            scheduleServerCheck(after: .milliseconds(10))
        } else {
            debounce?.cancel()
            serverTask?.cancel()
            editor?.setMarks([], source: Source.server)
        }
    }

    // MARK: Local

    private func runLocalCheck() {
        guard let editor, let storage = editor.textView.textStorage else { return }
        let n = storage.length
        if n == 0 {
            localIssues = []
            editor.setMarks([], source: Source.local)
            return
        }
        if n <= Self.syncLocalLimit {
            let t0 = CFAbsoluteTimeGetCurrent()
            applyLocal(LocalSyntaxCheck.check(utf16: Self.units(of: storage)))
            lastLocalMillis = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            return
        }
        // Big script: copying a megabyte on every key would cost more than the typing itself, so check once
        // typing pauses, on a background thread.
        localTask?.cancel()
        localTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, let storage = self.editor?.textView.textStorage else { return }
            let epoch = self.editEpoch
            let snapshot = Self.units(of: storage)
            let issues = await Task.detached(priority: .userInitiated) { LocalSyntaxCheck.check(utf16: snapshot) }.value
            guard !Task.isCancelled, epoch == self.editEpoch else { return }
            self.applyLocal(issues)
        }
    }

    private static func units(of storage: NSTextStorage) -> [UInt16] {
        let n = storage.length
        return [UInt16](unsafeUninitializedCapacity: n) { buf, count in
            storage.mutableString.getCharacters(buf.baseAddress!, range: NSRange(location: 0, length: n))
            count = n
        }
    }

    private func applyLocal(_ issues: [SyntaxIssue]) {
        localIssues = issues
        editor?.setMarks(issues, source: Source.local)
    }

    // MARK: Server

    func scheduleServerCheck(after delay: Duration = SyntaxMarker.serverDelay) {
        debounce?.cancel()
        guard serverEnabled else { return }
        debounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.startServerCheck()
        }
    }

    private func startServerCheck() {
        serverTask?.cancel()
        serverTask = Task { [weak self] in await self?.runServerCheck() }
    }

    /// The statements worth asking about: the visible ones and the one under the caret.
    private func statementsToCheck(_ editor: SQLEditorView) -> (window: [SQLStatement], ask: [SQLStatement]) {
        let all = editor.allStatements
        guard !all.isEmpty else { return ([], []) }
        let visible = editor.textView.visibleCharacterRange()
        let caret = editor.selectedRange.location
        var picked: [SQLStatement] = []
        for s in all {
            let span = NSRange(location: s.range.location, length: max(s.endOffset, s.range.upperBound) - s.range.location)
            let onScreen = NSIntersectionRange(span, visible).length > 0 || NSLocationInRange(visible.location, span)
            let underCaret = caret >= s.range.location && caret <= s.endOffset
            if onScreen || underCaret { picked.append(s) }
            if picked.count >= 40 { break }
        }
        if picked.isEmpty, let s = StatementSplitter.statement(at: caret, among: all) { picked = [s] }
        // A statement with a local mark (open string, missing bracket) would only get a second, vaguer mark.
        let ask = picked.filter { s in
            !localIssues.contains { NSLocationInRange($0.range.location, NSRange(location: s.range.location, length: max(s.endOffset - s.range.location, 1))) }
        }
        return (picked, ask)
    }

    private func runServerCheck() async {
        guard serverEnabled, let editor else { return }
        let epoch = editEpoch
        let (window, ask) = statementsToCheck(editor)
        let spans = window.map { NSRange(location: $0.range.location, length: max($0.endOffset, $0.range.upperBound) - $0.range.location) }
        guard !ask.isEmpty else {
            editor.setMarks([], source: Source.server, within: spans)
            serverChecksDone += 1
            return
        }
        guard let checker = await readyChecker() else { return }
        do {
            let issues = try await checker.check(ask, database: database())
            guard !Task.isCancelled, epoch == editEpoch, let editor = self.editor else { return }
            editor.setMarks(issues, source: Source.server, within: spans)
            serverChecksDone += 1
        } catch {
            if let e = error as? DataArmError, case .connectionLost = e { dropChecker() }
        }
    }

    /// Where a failed statement went wrong, asked of the server the same way as while typing.
    /// Nil when the server cannot point at a spot (or checking is off).
    func locate(_ statement: SQLStatement, database: String?) async -> SyntaxIssue? {
        guard serverEnabled, let checker = await readyChecker() else { return nil }
        return (try? await checker.check([statement], database: database))?.first
    }

    private func readyChecker() async -> ServerSyntaxChecker? {
        if let checker { return checker }
        if let u = unavailableUntil, ContinuousClock.now < u { return nil }
        if let opening { return await opening.value }
        let session = self.session
        let db = database()
        let task = Task<ServerSyntaxChecker?, Never> { [weak self] in
            // Skip entirely while disconnected.
            guard await session.isOpen else { return nil }
            do {
                let conn = try await session.makeQueryConnection(database: db)
                guard let self else { await conn.close(); return nil }
                self.checkConnection = conn
                let c = ServerSyntaxChecker(connection: conn)
                self.checker = c
                return c
            } catch {
                self?.unavailableUntil = ContinuousClock.now + .seconds(15)
                return nil
            }
        }
        opening = task
        let c = await task.value
        opening = nil
        return c
    }

    private func dropChecker() {
        checker = nil
        checkConnection = nil
        unavailableUntil = nil
    }

    func close() async {
        debounce?.cancel()
        serverTask?.cancel()
        localTask?.cancel()
        let c = checkConnection
        dropChecker()
        await c?.close()
    }
}
