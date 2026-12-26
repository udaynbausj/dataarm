import AppKit
import DataArmCore

/// Part of `--selftest-shell`: the marks on connection rows. Production with write access must stand out, on the
/// home window and in the tree, and every other idle row must stay quiet.
@MainActor
enum ConnectionMarksSelfTest {
    typealias Check = (String, Bool, String) -> Void

    private static func profile(_ name: String, _ group: String?, _ env: ConnectionEnvironment, readOnly: Bool = false) -> ConnectionProfile {
        ConnectionProfile(name: name, group: group, environment: env, host: "\(name).example.internal", user: "app", readOnly: readOnly)
    }

    private static func wait(_ seconds: Double = 5, until condition: () -> Bool) async {
        let start = ContinuousClock.now
        while !condition(), ContinuousClock.now - start < .seconds(seconds) { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Runs last: it points `AppServices.shared` at a store of its own and puts the old one back.
    static func run(check: Check) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-marks-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = AppServices.shared
        let services = AppServices(options: LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path]))
        AppServices.shared = services
        defer { AppServices.shared = before }

        let list = [profile("team-alpha", "Team", .development), profile("team-beta", "Team", .staging), profile("scratch", nil, .local),
                    profile("ledger-prod", nil, .production, readOnly: true), profile("store-prod", nil, .production)]
        _ = try? await services.store.load()
        _ = try? await services.store.addIfMissing(list)
        await homeChecks(services, check)
        await treeChecks(list, check)
    }

    private static func homeChecks(_ services: AppServices, _ check: Check) async {
        let home = WelcomeViewController(services: services)
        _ = home.view
        home.reload()
        await wait { !home.debugRows.isEmpty }
        check("home: loose connections, then folders", home.debugRows == ["scratch", "ledger-prod", "store-prod", "▾ Team", "team-alpha", "team-beta"],
              "\(home.debugRows)")
        check("home: the environment counts", home.debugEnvTexts == ["All 5", "Local 1", "Dev 1", "Staging 1", "Production 2"], "\(home.debugEnvTexts)")
        let readOnly = home.debugRowMarks("ledger-prod"), write = home.debugRowMarks("store-prod"), staging = home.debugRowMarks("team-beta")
        check("home: a production read-only row has no mark, and says it in words",
              readOnly?.badges == [] && readOnly?.tooltip?.hasPrefix("Production · read-only") == true, "\(String(describing: readOnly))")
        check("home: a production write row has only the RW mark",
              write?.badges == ["RW"] && write?.tooltip?.hasPrefix("Production · write access") == true, "\(String(describing: write))")
        check("home: a staging row has no mark", staging?.badges == [] && staging?.tooltip?.hasPrefix("Staging") == true, "\(String(describing: staging))")
        home.debugChoose(environment: .production)
        check("home: the environment filter", home.debugRows == ["ledger-prod", "store-prod"], "\(home.debugRows)")
        home.debugChoose(environment: nil)
        home.debugSearch("team")
        check("home: the search", home.debugRows == ["▾ Team", "team-alpha", "team-beta"], "\(home.debugRows)")
        home.debugSearch("nothing like this")
        check("home: no match says so", home.debugEmptyText == "No matches", "\(String(describing: home.debugEmptyText))")
        home.debugSearch("")
    }

    private static func treeChecks(_ list: [ConnectionProfile], _ check: Check) async {
        let wc = WorkspaceWindowController()
        _ = wc.window
        let tree = wc.sideTree
        await wc.loadProfiles()
        await wait { tree.debugTreeRows.contains("scratch") }
        check("tree: folders, then loose connections", tree.debugTreeRows == ["Team", "  team-alpha", "  team-beta", "scratch", "ledger-prod", "store-prod"],
              "\(tree.debugTreeRows)")
        func marks(_ name: String) -> (badges: [String], tooltip: String?)? {
            list.first { $0.name == name }.flatMap { tree.debugMarks(of: $0.id) }
        }
        check("tree: an idle production read-only row shows only its dot", marks("ledger-prod")?.badges == [], "\(String(describing: marks("ledger-prod")))")
        check("tree: an idle production write row shows the RW mark", marks("store-prod")?.badges == ["RW"], "\(String(describing: marks("store-prod")))")
        check("tree: an idle staging row shows only its dot", marks("team-beta")?.badges == [], "\(String(describing: marks("team-beta")))")
        check("tree: tooltips say it in words",
              marks("ledger-prod")?.tooltip?.hasPrefix("Production · read-only") == true
              && marks("store-prod")?.tooltip?.hasPrefix("Production · write access") == true
              && marks("team-beta")?.tooltip?.hasPrefix("Staging") == true && marks("scratch")?.tooltip?.hasPrefix("Local") == true,
              "\(String(describing: marks("ledger-prod")?.tooltip)) | \(String(describing: marks("store-prod")?.tooltip))")
        check("tree: the RW mark has its own tooltip", WriteMark.tip == "Production with write access", WriteMark.tip)

        // Connected rows: the tag and the lock, or the tag and RW.
        var opened: [LiveConnection] = []
        for var p in list where p.environment == .production {
            p.host = "127.0.0.1"; p.port = 33306; p.user = "root"; p.database = "dataarm_shop"
            if let l = try? await LiveConnection.open(p, secrets: InMemorySecretStore(), password: "dataarm") { wc.adopt(l); opened.append(l) }
        }
        await wait { marks("ledger-prod")?.badges.isEmpty == false }
        check("tree: a connected read-only production row shows the tag and the lock", marks("ledger-prod")?.badges == ["PROD", "Read-only"],
              "\(String(describing: marks("ledger-prod")?.badges))")
        check("tree: a connected production write row shows the tag and RW", marks("store-prod")?.badges == ["PROD", "RW"],
              "\(String(describing: marks("store-prod")?.badges))")
        let menu = WorkspaceWindowController.outline(of: wc.switcherMenu())
        check("menu: the connected ones come first, then the others", menu.prefix(3) == ["Connected", "ledger-prod", "store-prod"]
              && menu.contains("Connections") && menu.contains("team-alpha"), "\(menu)")
        for l in opened { _ = await wc.disconnect(l.id) }
    }
}
