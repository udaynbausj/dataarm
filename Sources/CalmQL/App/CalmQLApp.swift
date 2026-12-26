import AppKit
import CalmQLCore

/// Entry point for the real app. `main.swift` calls `CalmQLApp.run()`.
@MainActor
enum CalmQLApp {
    private static var delegate: AppDelegate?

    static var isScreenshotRun: Bool { CommandLine.arguments.contains("--screenshot-dir") }

    static func run() {
        if CommandLine.arguments.contains("--selftest-shell") {
            ShellSelfTest.run()
            return
        }
        if CommandLine.arguments.contains("--selftest-release") {
            ReleaseSelfTest.run()
            return
        }
        if CommandLine.arguments.contains("--selftest-services") {
            ServicesSelfTest.run()
            return
        }
        // The subclass must be created first: it makes Quit work while a sheet is open.
        let app = CalmQLApplication.shared
        // A screenshot run must not take the keyboard from whoever is using the Mac:
        // no Dock icon, and never brought to the front.
        app.setActivationPolicy(isScreenshotRun ? .accessory : .regular)
        let delegate = AppDelegate()
        self.delegate = delegate
        app.delegate = delegate
        app.run()
    }
}

/// `terminate(_:)` does nothing while a window has a sheet attached: AppKit never reaches
/// `applicationShouldTerminate`, so ⌘Q, the Dock's Quit and Apple events were all silently ignored.
/// We end the sheets first (as Cancel), then quit.
final class CalmQLApplication: NSApplication {
    override func terminate(_ sender: Any?) {
        var endedSheet = false
        for window in windows {
            if let sheet = window.attachedSheet {
                Self.cancel(sheet)
                window.endSheet(sheet, returnCode: .cancel)
                endedSheet = true
            }
        }
        if endedSheet {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { super.terminate(sender) }
        } else {
            super.terminate(sender)
        }
    }

    /// A running export hears "cancel" first (its Esc handler stops the job), then the sheet goes.
    /// A SwiftUI sheet (the connection form) has no such handler, and sending it one anyway crashes.
    static func cancel(_ sheet: NSWindow) {
        let cancel = #selector(NSResponder.cancelOperation(_:))
        guard let controller = sheet.contentViewController, controller.responds(to: cancel) else { return }
        NSApp.sendAction(cancel, to: controller, from: nil)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var services: AppServices!
    private var updates = UpdateController()
    private var quitApproved = false
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let options = LaunchOptions()
        ShellTheme.Motion.forceReduced = options.reduceMotion
        services = AppServices(options: options)
        AppServices.shared = services
        // The appearance chosen in Settings, unless a launch flag says otherwise.
        AppSettings.applyAppearance()
        if options.dark { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if options.light { NSApp.appearance = NSAppearance(named: .aqua) }
        GridOptions.restore()
        AppIcon.installIfMissing()
        _ = AppInfo.launchedAt
        MainMenu.install(delegate: self, updatesEnabled: updates.isEnabled)

        let welcome = services.makeWelcome()
        if options.openTestConnection {
            openTestConnection(options)
        } else {
            welcome.present()
            LaunchClock.report("window ordered in")
            DispatchQueue.main.async { LaunchClock.report("first runloop turn after") }
            if options.showForm { welcome.beginNewConnection() }
            if options.showEditForm { welcome.beginEditFirstConnection() }
            if options.showImport { welcome.beginImport(.dataGrip) }
            if options.showImportWorkbench { welcome.beginImport(services.workbenchSource) }
            if options.showProdConfirm { welcome.beginProdConfirmDemo() }
        }
        if !CalmQLApp.isScreenshotRun { NSApp.activate(ignoringOtherApps: true) }
        if options.showReport { ReportWindowController.shared.present() }
        updates.checkAtLaunch()
        ScreenshotFlag.runIfRequested()
    }

    /// Cancels the first quit, closes sessions (so SSH tunnels die), then quits again.
    /// `.terminateLater` is avoided: it runs the loop in a mode where our async work does not run.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let services, !quitApproved, !services.activeWorkspaces.isEmpty else { return .terminateNow }
        guard !quitting else { return .terminateCancel }
        quitting = true
        Task {
            let ok = await services.prepareToQuit()
            quitting = false
            if ok {
                quitApproved = true
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }

    @objc func newConnection(_ sender: Any?) {
        let welcome = services.makeWelcome()
        welcome.present()
        welcome.beginNewConnection()
    }

    @objc func importFromDataGrip(_ sender: Any?) {
        let welcome = services.makeWelcome()
        welcome.present()
        welcome.beginImport(.dataGrip)
    }

    @objc func importFromWorkbench(_ sender: Any?) {
        let welcome = services.makeWelcome()
        welcome.present()
        welcome.beginImport(services.workbenchSource)
    }

    @objc func showWelcome(_ sender: Any?) {
        services.makeWelcome().present()
    }

    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: AppInfo.aboutOptions())
    }

    @objc func checkForUpdates(_ sender: Any?) { updates.checkNow() }

    @objc func reportProblem(_ sender: Any?) { ReportWindowController.shared.present() }

    // MARK: Test launch flag

    /// Opens a workspace on the Docker test database without saving anything.
    private func openTestConnection(_ options: LaunchOptions) {
        let env = options.testEnvironment
        let profile = ConnectionProfile(
            name: env == .production ? "shop-prod (read replica)" : "Local Docker",
            group: nil, environment: env,
            color: env == .production ? .red : env == .staging ? .orange : .green,
            host: "127.0.0.1", port: 33306, user: "root", database: "calmql_shop",
            tls: .preferred, readOnly: env == .production && !options.testWrite)
        Task {
            let session = Session(profile: profile, password: "calmql")
            do {
                try await session.open()
                services.openWorkspace(profile: profile, session: session, serverVersion: await session.serverVersion)
                guard let wc = services.workspaces[profile.id] else { return }
                WorkspaceDebugFlags.apply(to: wc)
                if !options.openTables.isEmpty { wc.debugOpenTables(named: options.openTables) }
                if let sql = options.openQuery { wc.debugOpenQueryTab(sql) }
                if options.showPalette { wc.debugShowPalette() }
                if options.simulateLoss { wc.simulateLoss() }
                if options.debugActions { debugPrintActions() }
                if CommandLine.arguments.contains("--open-second-connection") { await openSecondTestConnection(wc) }
            } catch {
                FileHandle.standardError.write(Data("open-test-connection failed: \(error.calmqlMessage)\n".utf8))
                services.makeWelcome().present()
            }
        }
    }

    /// `--open-second-connection`: the same Docker server as a second, production, read-only connection,
    /// so two-connection states can be looked at and tested.
    private func openSecondTestConnection(_ wc: WorkspaceWindowController) async {
        let p = ConnectionProfile(name: "shop-replica", group: nil, environment: .production, color: .red,
                                  host: "127.0.0.1", port: 33306, user: "root", database: "calmql_shop",
                                  tls: .preferred, readOnly: true)
        let session = Session(profile: p, password: "calmql")
        guard (try? await session.open()) != nil else { return }
        wc.adopt(LiveConnection(profile: p, session: session, serverVersion: await session.serverVersion))
    }

    private func debugPrintActions() {
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            for (name, sel) in [("runQuery", #selector(CalmQLTabCommands.runQuery(_:))),
                                ("cancelQuery", #selector(CalmQLTabCommands.cancelQuery(_:))),
                                ("newQueryTab", #selector(CalmQLWorkspaceCommands.newQueryTab(_:))),
                                ("applyEdits", #selector(CalmQLTabCommands.applyEdits(_:)))] {
                let target = NSApp.target(forAction: sel)
                print("action \(name): target=\(target.map { String(describing: type(of: $0)) } ?? "nil")")
            }
            NSApp.sendAction(#selector(CalmQLTabCommands.runQuery(_:)), to: nil, from: nil)
            fflush(stdout)
        }
    }
}
