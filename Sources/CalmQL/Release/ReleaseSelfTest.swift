import AppKit
import CalmQLCore

/// `--selftest-release`: the menu items, the update notice and the problem report. Needs no database and
/// makes no network call. Windows are never shown.
@MainActor
enum ReleaseSelfTest {
    private static var total = 0
    private static var failures = 0

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        runAll()
        print(failures == 0 ? "release selftest: all \(total) checks passed" : "release selftest: \(failures) of \(total) failed")
        fflush(stdout)
        exit(failures == 0 ? 0 : 1)
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) \(detail())") }
        fflush(stdout)
    }

    private static func titles(_ menu: NSMenu?) -> [String] { menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? [] }

    private static func runAll() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("calmql-release-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let services = AppServices(options: LaunchOptions(arguments: ["calmql", "--store-dir", dir.path]))
        AppServices.shared = services
        let delegate = NSObject()

        // Menus
        MainMenu.install(delegate: delegate, updatesEnabled: false)
        var appMenu = NSApp.mainMenu?.items.first?.submenu
        check("app menu has About CalmQL", titles(appMenu).first == "About CalmQL", "\(titles(appMenu))")
        check("no update address: no Check for Updates item", !titles(appMenu).contains("Check for Updates…"))
        check("Help menu has Report a Problem…", titles(NSApp.helpMenu).contains("Report a Problem…"), "\(titles(NSApp.helpMenu))")
        MainMenu.install(delegate: delegate, updatesEnabled: true)
        appMenu = NSApp.mainMenu?.items.first?.submenu
        check("update address set: Check for Updates… right under About CalmQL",
              titles(appMenu).prefix(2).elementsEqual(["About CalmQL", "Check for Updates…"]), "\(titles(appMenu))")
        check("the feature is off with no address and no test feed",
              !UpdateController(arguments: ["calmql"], address: nil).isEnabled)
        check("a test feed turns it on", UpdateController(arguments: ["calmql", "--update-feed-json", "{}"], address: nil).isEnabled)

        // Version info
        let about = AppInfo.aboutOptions()
        check("About panel carries version and build", about[.applicationVersion] as? String == AppInfo.version
              && about[.version] as? String == AppInfo.build)
        check("About panel shows the commit", (about[.credits] as? NSAttributedString)?.string.contains(AppInfo.commit) == true)

        // Launch gate
        let https = URL(string: "https://example.com/update.json")
        let now = Date()
        func allowed(_ args: [String], _ address: URL? = https, last: Date? = nil) -> Bool {
            UpdateController.launchCheckAllowed(arguments: ["calmql"] + args, address: address, lastCheck: last, now: now)
        }
        check("launch check runs on a plain launch", allowed([]))
        check("launch check never runs without an address", !allowed([], nil))
        check("launch check never runs with --store-dir", !allowed(["--store-dir", "/x"]))
        check("launch check never runs with --screenshot-dir", !allowed(["--screenshot-dir", "/x"]))
        check("launch check never runs in a self-test", !allowed(["--selftest-shell"]))
        check("launch check runs at most once a day", !allowed([], last: now.addingTimeInterval(-3600)))
        check("launch check runs again after a day", allowed([], last: now.addingTimeInterval(-90_000)))

        // Notice card, in a window that is never shown
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        let newer = UpdateNotice(build: AppInfo.buildNumber + 5, version: "9.9.9", url: URL(string: "https://example.com/CalmQL.dmg")!, notes: "Faster exports.")
        let card = UpdateNoticeView.place(in: window)
        card.show(newer: newer)
        window.contentView?.layoutSubtreeIfNeeded()
        check("a newer build shows a card with Download", card.superview != nil && card.hasDownloadButton && card.titleText.contains("9.9.9"))
        check("the card shows the notes", card.detailText == "Faster exports.")
        card.show(message: "CalmQL is up to date")
        check("an up-to-date answer has no Download button", !card.hasDownloadButton)
        _ = UpdateNoticeView.place(in: window)
        check("one card per window", window.contentView?.subviews.compactMap { $0 as? UpdateNoticeView }.count == 1)

        // Problem report: no names, no messages, no paths
        let secretHost = "zz-secret-host.example.com", secretUser = "zz-secret-user", secretConn = "zz-secret-connection"
        let secretDB = "zz_secret_db", secretTable = "zz_secret_table"
        let profile = ConnectionProfile(name: secretConn, group: nil, environment: .local, color: .green, host: secretHost, port: 33306,
                                        user: secretUser, database: secretDB, tls: .preferred, readOnly: false)
        let live = LiveConnection(profile: profile, session: Session(profile: profile, password: "zz-secret-password"), serverVersion: "8.0.36")
        ProblemLog.shared.clear()
        _ = CalmQLError.server(code: 1146, sqlState: "42S02", message: "Table '\(secretDB).\(secretTable)' doesn't exist (SELECT * FROM \(secretTable))").message
        _ = CalmQLError.connectionFailed("could not reach \(secretHost) as \(secretUser)").message
        _ = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "open \(NSHomeDirectory())/secret.sql"]).calmqlMessage
        let text = ProblemReport.text(ProblemReportSource.facts(connections: [live]))
        print(text)
        for secret in [secretHost, secretUser, secretConn, secretDB, secretTable, "zz-secret-password", "SELECT", "doesn't exist",
                       NSHomeDirectory(), NSUserName()] {
            check("report does not contain \"\(secret)\"", !text.contains(secret))
        }
        check("report has the version line", text.contains("CalmQL \(AppInfo.version) (build \(AppInfo.build), commit \(AppInfo.commit))"))
        check("report has chip, memory and MySQL version", text.contains("Chip: ") && text.contains("Memory in use: ") && text.contains("MySQL 8.0.36"))
        check("report has the problem kinds and the MySQL number", text.contains("server  error 1146") && text.contains("connection-failed"))
        check("memory reading works", (ProcessFacts.footprintBytes ?? 0) > 1_000_000)

        // The window shows what Copy copies
        let crashDir = dir.appendingPathComponent("crashes", isDirectory: true)
        try? FileManager.default.createDirectory(at: crashDir, withIntermediateDirectories: true)
        ReportWindowController.crashDirectory = crashDir
        let report = ReportWindowController.shared
        report.refresh()
        check("no crash files: no crash button", report.crashFiles.isEmpty)
        try? Data().write(to: crashDir.appendingPathComponent("CalmQL-2026-11-25-120000.ips"))
        try? Data().write(to: crashDir.appendingPathComponent("Other-2026.ips"))
        report.refresh()
        check("only CalmQL* crash files are found", report.crashFiles.map(\.lastPathComponent) == ["CalmQL-2026-11-25-120000.ips"])
        check("the window text is the report", report.textView.string.hasPrefix("CalmQL \(AppInfo.version)"))
    }
}
