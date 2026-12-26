import AppKit
import CalmQLCore

/// What the app was started with. Everything except `--store-dir` is for testing the UI by hand.
struct LaunchOptions {
    var storeDirectory: URL?
    var dark = false
    var light = false
    var openTestConnection = false
    var testEnvironment: ConnectionEnvironment = .local
    var showForm = false
    var showEditForm = false
    var showPalette = false
    var openTables: [String] = []
    var openQuery: String?
    var simulateLoss = false
    var showImport = false
    var debugActions = false
    var envFilter: String?
    var showProdConfirm = false
    var welcomeSearch: String?
    var reduceMotion = false
    var screenshotMode = false
    var showReport = false
    var showImportWorkbench = false
    /// With `--open-test-connection --test-env production`: the test connection can write (no read-only), to look at that mark.
    var testWrite = false
    /// Only with `--store-dir`: the Workbench file to read instead of the real one.
    var workbenchFile: URL?
    /// Only with `--store-dir`: `--welcome-size 700x520` sizes the home window, to look at its smallest size.
    var welcomeSize: NSSize?

    init(arguments: [String] = CommandLine.arguments) {
        func value(after flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if let dir = value(after: "--store-dir") { storeDirectory = URL(fileURLWithPath: dir, isDirectory: true) }
        dark = arguments.contains("--dark")
        light = arguments.contains("--light")
        openTestConnection = arguments.contains("--open-test-connection") || arguments.contains("--show-palette")
            || value(after: "--open-tables") != nil || value(after: "--open-query") != nil || arguments.contains("--simulate-loss")
        if let env = value(after: "--test-env"), let e = ConnectionEnvironment(rawValue: env) { testEnvironment = e }
        showForm = arguments.contains("--show-form")
        showEditForm = arguments.contains("--show-edit-form")
        showPalette = arguments.contains("--show-palette")
        showImport = arguments.contains("--show-import")
        openTables = value(after: "--open-tables")?.split(separator: ",").map(String.init) ?? []
        openQuery = value(after: "--open-query")
        simulateLoss = arguments.contains("--simulate-loss")
        debugActions = arguments.contains("--debug-actions")
        envFilter = value(after: "--env-filter")
        showProdConfirm = arguments.contains("--show-prod-confirm")
        welcomeSearch = value(after: "--welcome-search")
        reduceMotion = arguments.contains("--reduce-motion")
        screenshotMode = arguments.contains("--screenshot-dir")
        showReport = arguments.contains("--show-report")
        showImportWorkbench = arguments.contains("--show-import-workbench")
        testWrite = arguments.contains("--test-write")
        if storeDirectory != nil, let t = value(after: "--welcome-size")?.split(separator: "x").compactMap({ Double($0) }), t.count == 2 {
            welcomeSize = NSSize(width: t[0], height: t[1])
        }
        if storeDirectory != nil, let f = value(after: "--workbench-file") { workbenchFile = URL(fileURLWithPath: f) }
        if let dir = value(after: "--report-crash-dir") { ReportWindowController.crashDirectory = URL(fileURLWithPath: dir, isDirectory: true) }
    }
}

extension LaunchOptions {
    /// MySQL Workbench as an import source. In a `--store-dir` run it never looks at the real Library folder:
    /// it reads `--workbench-file`, or a path that does not exist.
    func workbenchSource() -> ImportSource {
        guard let dir = storeDirectory else { return .workbench() }
        return .workbench(defaultFile: workbenchFile ?? dir.appendingPathComponent("no-workbench/connections.xml"))
    }
}

/// Shared objects: the saved connections, the password store, and the open workspace windows.
@MainActor
final class AppServices {
    static var shared: AppServices!

    let store: ConnectionStore
    let secrets: SecretStore
    /// Looks at the program a connection was imported from. `nil` in a `--store-dir` run, so a test never touches the
    /// real Keychain; the self-test puts a fake here.
    var importedPasswords: ImportedPasswordReader?
    let options: LaunchOptions
    let preferences: AppPreferences
    /// The one main window, made on first connect.
    /// Settable so a self-test can hand over a window it keeps off screen.
    var mainWindow: WorkspaceWindowController?
    private var pendingCloses: [Task<Void, Never>] = []
    private(set) var welcome: WelcomeWindowController!

    /// Connected profiles, each mapped to the main window that holds it.
    var workspaces: [UUID: WorkspaceWindowController] {
        guard let m = mainWindow else { return [:] }
        return Dictionary(uniqueKeysWithValues: m.live.keys.map { ($0, m) })
    }
    var workspaceCount: Int { mainWindow == nil ? 0 : 1 }
    var activeWorkspaces: [WorkspaceWindowController] { mainWindow.map { [$0] } ?? [] }

    /// The main window, made (and shown) when needed.
    @discardableResult
    func showMainWindow() -> WorkspaceWindowController {
        if let m = mainWindow { m.present(); return m }
        let m = WorkspaceWindowController()
        mainWindow = m
        m.present()
        return m
    }

    init(options: LaunchOptions) {
        self.options = options
        preferences = AppPreferences(directory: options.storeDirectory)
        if let dir = options.storeDirectory {
            store = ConnectionStore(directory: dir)
            secrets = InMemorySecretStore()
            importedPasswords = nil
        } else {
            store = ConnectionStore()
            secrets = KeychainSecretStore()
            importedPasswords = .keychain
        }
    }

    /// Deletes a saved connection and everything kept for it on this Mac. If it is open in the main window its
    /// tabs close first (each asks, as ⌘W does). Returns false when the person kept a tab open, and nothing is removed.
    /// Returns the problems found (empty when all is gone).
    func deleteConnection(_ profile: ConnectionProfile) async -> (deleted: Bool, problems: [String]) {
        let id = profile.id
        if let m = mainWindow, !(await m.disconnect(id)) { return (false, []) }
        var problems: [String] = []
        do { try await store.delete(id: id) } catch { return (false, [error.localizedDescription]) }

        QueryStores.forget(connection: id)
        QueryTabs.forget(connection: id)
        ProductionApplyGate.shared.forget(profileID: id)
        TableFilterHandoff.forget(profileID: id)
        FilterHistoryStore.forget(profileID: id)
        preferences.forget(connection: id)

        let dir = QueryStores.baseDirectory
        let secrets = self.secrets
        let report = await ConnectionData.removeEverything(for: id, in: dir, saved: QueryStores.savedQueries,
                                                           boards: MetricsStores.store, secrets: secrets)
        problems += report.problems
        if !report.leftovers.isEmpty {
            problems.append("\(report.leftovers.count) file(s) still mention this connection: "
                            + report.leftovers.map(\.lastPathComponent).joined(separator: ", "))
        }
        NotificationCenter.default.post(name: .calmqlSavedQueriesDidChange, object: nil)
        return (true, problems)
    }

    /// The text both delete dialogs show.
    static let deleteWarning = "This removes the connection, its password, and its consoles, history and other saved data from this Mac. The database itself is not touched. This can’t be undone."

    var workbenchSource: ImportSource { options.workbenchSource() }

    func makeWelcome() -> WelcomeWindowController {
        if welcome == nil { welcome = WelcomeWindowController(services: self) }
        return welcome
    }

    // MARK: Opening

    /// Connects `profile` in the main window (made if needed) and closes the welcome window.
    /// Throws what `Session.open()` throws; nothing is left open in that case.
    /// `forceReadOnly` opens this one session read-only without touching the saved profile.
    func connect(_ profile: ConnectionProfile, forceReadOnly: Bool = false) async throws {
        let m = showMainWindow()
        if m.live[profile.id] == nil {
            try await m.connectNow(profile, forceReadOnly: forceReadOnly)
        }
        m.sideTree.reveal(connection: profile.id)
        welcome?.window?.orderOut(nil)
    }

    /// Hands an open session to the main window (the test launch flags open their own).
    func openWorkspace(profile: ConnectionProfile, session: Session, serverVersion: String) {
        let m = showMainWindow()
        m.adopt(LiveConnection(profile: profile, session: session, serverVersion: serverVersion))
        welcome?.window?.orderOut(nil)
    }

    func mainWindowDidClose(_ m: WorkspaceWindowController) {
        guard mainWindow === m else { return }
        mainWindow = nil
        for session in m.sessions {
            let task = Task { await session.close() }
            pendingCloses.append(task)
        }
        // Defer one turn so the closing window finishes first.
        DispatchQueue.main.async { [self] in
            if mainWindow == nil { makeWelcome().present() }
        }
    }

    /// For quit: ask each window's tabs, then close every session. Returns false if the user said no.
    func prepareToQuit() async -> Bool {
        for wc in activeWorkspaces {
            if !(await wc.confirmClose()) { return false }
        }
        for wc in activeWorkspaces { wc.markCloseApproved() }
        let sessions = activeWorkspaces.flatMap(\.sessions)
        // At the same time: quitting takes about as long as one close, not the sum.
        await withTaskGroup(of: Void.self) { group in
            for s in sessions { group.addTask { await s.close() } }
        }
        for t in pendingCloses { await t.value }
        return true
    }
}
