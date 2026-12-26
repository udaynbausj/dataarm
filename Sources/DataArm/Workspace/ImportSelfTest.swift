import AppKit
import DataArmCore

/// Part of `--selftest-shell`: MySQL Workbench import, from a file to a working connection, against the Docker
/// database (port 33306). No sheet is shown: it calls the same two functions the sheet calls
/// (`ImportPlan.decide` and `ImportPlan.perform`). The other program's Keychain is a fake that counts its calls;
/// the real one is never asked.
@MainActor
enum ImportSelfTest {
    typealias Check = (String, Bool, String) -> Void

    private static let rootID = "11111111-1111-4111-8111-111111111111"
    private static let roID = "22222222-2222-4222-8222-222222222222"
    private static let sshID = "33333333-3333-4333-8333-333333333333"
    private static let socketID = "44444444-4444-4444-8444-444444444444"
    private static let legacyID = "55555555-5555-4555-8555-555555555555"

    private static func conn(id: String, name: String, driver: String = "com.mysql.rdbms.mysql.driver.native",
                             hostIdentifier: String? = nil, _ params: [(String, String)]) -> String {
        let hi = hostIdentifier.map { "<value type=\"string\" key=\"hostIdentifier\">\($0)</value>" } ?? ""
        let ps = params.map { "<value type=\"string\" key=\"\($0.0)\">\($0.1)</value>" }.joined(separator: "\n")
        return """
        <value type="object" struct-name="db.mgmt.Connection" id="\(id)">
          <link type="object" struct-name="db.mgmt.Driver" key="driver">\(driver)</link>
          \(hi)
          <value type="dict" key="parameterValues">
          \(ps)
          </value>
          <value type="string" key="name">\(name)</value>
        </value>
        """
    }

    static func fixture() -> Data {
        let list = [
            conn(id: rootID, name: "Local/Docker root", hostIdentifier: "Mysql@127.0.0.1:33306",
                 [("hostName", "127.0.0.1"), ("port", "33306"), ("userName", "root"), ("useSSL", "1")]),
            conn(id: roID, name: "Local/Docker read only", hostIdentifier: "Mysql@127.0.0.1:33306",
                 [("hostName", "127.0.0.1"), ("port", "33306"), ("userName", "dataarm_ro"), ("schema", "dataarm_shop"), ("useSSL", "1")]),
            conn(id: sshID, name: "Remote/Shop prod", driver: "com.mysql.rdbms.mysql.driver.native_sshtun",
                 hostIdentifier: "Mysql@db.example.internal:3306@bastion.example.com:2222",
                 [("hostName", "db.example.internal"), ("port", "3306"), ("userName", "report"), ("useSSL", "2"),
                  ("sshHost", "bastion.example.com:2222"), ("sshUserName", "deploy"), ("sshKeyFile", "/Users/example/.ssh/example_key.pem")]),
            conn(id: socketID, name: "Local socket", driver: "com.mysql.rdbms.mysql.driver.native_socket",
                 [("socket", "/tmp/mysql.sock"), ("userName", "root")]),
            // An old file: the password is in the file, and the Keychain has nothing for it.
            conn(id: legacyID, name: "Legacy/Old Docker", hostIdentifier: "Mysql@legacy-docker:33306",
                 [("hostName", "127.0.0.1"), ("port", "33306"), ("userName", "root"), ("password", "dataarm"), ("useSSL", "0")]),
        ].joined(separator: "\n")
        return Data("""
        <?xml version="1.0"?>
        <data grt_format="2.0">
          <value type="list" content-type="object" content-struct-name="db.mgmt.Connection">
          \(list)
          </value>
        </data>
        """.utf8)
    }

    /// A fake for another program's Keychain. It counts how often it is asked, and answers like Workbench's items would.
    private final class FakeKeychain: @unchecked Sendable {
        private let lock = NSLock()
        private var existsCalls = 0, readCalls = 0
        var refuse = false
        var exists: Int { lock.lock(); defer { lock.unlock() }; return existsCalls }
        var reads: Int { lock.lock(); defer { lock.unlock() }; return readCalls }

        private func answer(_ item: KeychainItem) -> DataGripPasswords.Answer {
            switch (item.service, item.account) {
            case ("Mysql@127.0.0.1:33306", "root"?): return .found("dataarm")
            case ("Mysql@127.0.0.1:33306", "dataarm_ro"?): return .found("dataarm_ro_pw")
            default: return .none
            }
        }

        var reader: ImportedPasswordReader {
            ImportedPasswordReader(
                exists: { [self] item in
                    lock.lock(); existsCalls += 1; lock.unlock()
                    if refuse { return true }
                    if case .found = answer(item) { return true }
                    return false
                },
                read: { [self] item in
                    lock.lock(); readCalls += 1; let r = refuse; lock.unlock()
                    return r ? .refused : answer(item)
                })
        }
    }

    private static func select1(_ l: LiveConnection) async -> String? {
        guard let q = try? await l.session.makeQueryConnection(),
              let r = try? await q.run("SELECT 1"), case .text(let s)? = r.rows.first?.first else { return nil }
        await q.close()
        return s
    }

    static func run(services: AppServices, wc: WorkspaceWindowController, check report: Check) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { report(name, ok, detail) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-import-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("connections.xml")
        try? fixture().write(to: file)

        // The launch option points the import at the file, but only together with --store-dir.
        let withBoth = LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path, "--workbench-file", file.path])
        let fileOnly = LaunchOptions(arguments: ["dataarm", "--workbench-file", file.path])
        check("import: --workbench-file is honoured only with --store-dir", withBoth.workbenchFile == file && fileOnly.workbenchFile == nil)
        let source = withBoth.workbenchSource()
        let nowhere = LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path]).workbenchSource()
        let nothing = ImportPlan.decide(source: nowhere, found: nowhere.find(nil), existing: [])
        check("import: no file in a test run finds nothing and offers Choose File…",
              nothing.title == "No MySQL Workbench connections found" && nothing.buttons.first?.title == "Choose File…"
              && nothing.text.contains("~/Library/Application Support/MySQL/Workbench/connections.xml"), "\(nothing)")

        // Decide.
        _ = try? await services.store.load()
        let before = await services.store.profiles
        let found = source.find(nil)
        let prompt = ImportPlan.decide(source: source, found: found, existing: Set(before.map(\.id)))
        check("import: asks to import 4 and says 1 was skipped, 1 read-only",
              prompt.title == "Import 4 connections from MySQL Workbench?"
              && prompt.text.contains("1 skipped: local socket connections are not supported.")
              && prompt.text.contains("1 production connection will be read-only.")
              && prompt.text.contains("DataArm does not read any password now.")
              && prompt.buttons.map(\.title) == ["Import", "Cancel"], "\(prompt)")
        check("import: a test run has no real Keychain reader", services.importedPasswords == nil)
        check("import: Import menu on the welcome window lists both sources", {
            let menu = services.makeWelcome().importMenu
            return menu.items.map(\.title) == ["From DataGrip…", "From MySQL Workbench…"]
        }())

        check("import: the tree's + menu has both imports, DataGrip first",
              wc.sideTree.addMenuTitles == ["New Connection…", "New Console", "—", "Import from DataGrip…", "Import from MySQL Workbench…"], "\(wc.sideTree.addMenuTitles)")
        MainMenu.install(delegate: NSObject())
        let fileMenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "File" }?.submenu
        let fileTitles = fileMenu?.items.map(\.title) ?? []
        check("import: File menu has both imports under New Connection…",
              fileTitles.firstIndex(of: "Import from DataGrip…") == (fileTitles.firstIndex(of: "New Connection…") ?? -9) + 1
              && fileTitles.firstIndex(of: "Import from MySQL Workbench…") == (fileTitles.firstIndex(of: "New Connection…") ?? -9) + 2, "\(fileTitles)")

        // Do. Nothing may look at the other program's Keychain during the import.
        let fake = FakeKeychain()
        services.importedPasswords = fake.reader
        defer { services.importedPasswords = nil }
        let outcome = try? await ImportPlan.perform(.importConnections, source: source, found: found, store: services.store, secrets: services.secrets)
        check("import: 4 added with the new message", outcome?.added == 4
              && outcome?.message == "Imported 4 connections. Each password is read the first time you open that connection.", "\(String(describing: outcome))")
        check("import: the import itself made 0 exists calls and 0 read calls", fake.exists == 0 && fake.reads == 0, "exists \(fake.exists), read \(fake.reads)")

        // The store.
        let after = await services.store.profiles
        func saved(_ id: String) -> ConnectionProfile? { after.first { $0.id == UUID(uuidString: id) } }
        let root = saved(rootID), ro = saved(roID), ssh = saved(sshID), legacy = saved(legacyID)
        check("import: names and folders", root?.name == "Docker root" && root?.group == "Local" && ro?.name == "Docker read only" && ro?.group == "Local"
              && ssh?.name == "Shop prod" && ssh?.group == "Remote" && legacy?.name == "Old Docker" && legacy?.group == "Legacy",
              "\(after.map { "\($0.group ?? "-")/\($0.name)" })")
        check("import: host, port, user, database, TLS", root?.host == "127.0.0.1" && root?.port == 33306 && root?.user == "root" && root?.database == nil && root?.tls == .preferred
              && ro?.user == "dataarm_ro" && ro?.database == "dataarm_shop" && legacy?.tls == .disabled && ssh?.tls == .required)
        check("import: SSH fields", ssh?.host == "db.example.internal" && ssh?.port == 3306
              && ssh?.ssh == SSHTunnelConfig(host: "bastion.example.com", port: 2222, user: "deploy", keyPath: "/Users/example/.ssh/example_key.pem"), "\(String(describing: ssh?.ssh))")
        check("import: the production one is read-only, the others are not", ssh?.environment == .production && ssh?.readOnly == true && root?.readOnly == false && ro?.readOnly == false,
              "\(String(describing: ssh?.environment)) \(String(describing: ssh?.readOnly))")
        check("import: skipped count and reason", found.skipped.count == 1 && found.skipped[0].reason == "local socket connections are not supported"
              && !after.contains { $0.name == "Local socket" })
        let json = (try? JSONEncoder().encode(after)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let onDisk = (try? String(contentsOf: services.options.storeDirectory!.appendingPathComponent("connections.json"), encoding: .utf8))
            ?? (try? FileManager.default.contentsOfDirectory(atPath: services.options.storeDirectory!.path).compactMap {
                try? String(contentsOf: services.options.storeDirectory!.appendingPathComponent($0), encoding: .utf8) }.joined()) ?? ""
        check("import: no password is inside any profile", !json.contains("\"password\"") && !json.contains("dataarm_ro_pw")
              && !onDisk.contains("dataarm_ro_pw") && !onDisk.lowercased().contains("\"password\""))

        // Again: nothing is added.
        let again = ImportPlan.decide(source: source, found: source.find(nil), existing: Set(after.map(\.id)))
        let second = try? await ImportPlan.perform(.importConnections, source: source, found: source.find(nil), store: services.store,
                                                   secrets: services.secrets)
        let count = await services.store.profiles.count
        check("import: the same file again adds nothing", again.title == "Everything is already imported" && second?.added == 0 && count == after.count,
              "\(again.title) \(String(describing: second?.added)) \(count) vs \(after.count)")

        // Only the old file's plain-text password was saved at import; the others wait for the first connect.
        func secret(_ id: String) -> String? { ((try? services.secrets.password(for: UUID(uuidString: id)!)) ?? nil) }
        check("import: only the old file's password is in the secret store, and the profiles point at the other program's items",
              secret(legacyID) == "dataarm" && secret(rootID) == nil && secret(roID) == nil && secret(sshID) == nil
              && root?.importedPassword == KeychainItem(service: "Mysql@127.0.0.1:33306", account: "root")
              && ssh?.importedPassword == KeychainItem(service: "Mysql@db.example.internal:3306@bastion.example.com:2222", account: "report"))

        // The main window shows them, in their folders, without a reload by hand.
        _ = await wait(5) { wc.sideTree.visibleConnectionNames.contains("Docker root") && wc.sideTree.visibleConnectionNames.contains("Old Docker") }
        let titles = wc.sideTree.visibleRowTitles
        let names = wc.sideTree.visibleConnectionNames
        func indexOf(_ prefix: String) -> Int? { titles.firstIndex { $0.hasPrefix(prefix) } }
        check("import: the main window's tree shows them in their folders",
              names.contains("Docker root") && names.contains("Docker read only") && names.contains("Shop prod") && names.contains("Old Docker")
              && !names.contains("Local socket") && indexOf("Local") != nil && indexOf("Remote") != nil && indexOf("Legacy") != nil
              && (indexOf("Local") ?? .max) < (indexOf("Docker root") ?? -1) && (indexOf("Remote") ?? .max) < (indexOf("Shop prod") ?? -1), "\(titles)")

        // Really connect with what was imported.
        func connectOnce(_ p: ConnectionProfile, _ label: String) async {
            try? await wc.connectNow(p, forceReadOnly: false)
            guard let l = wc.live[p.id] else { check("import: \(label) connects and runs SELECT 1", false, "no session"); return }
            let one = await select1(l)
            _ = await wait(5) { l.schema.state == .loaded }
            check("import: \(label) connects and runs SELECT 1", one == "1" && l.schema.state == .loaded, "SELECT 1 -> \(String(describing: one)), schema \(l.schema.state)")
            if p.id == UUID(uuidString: roID) {
                var wrote = false
                if let q = try? await l.session.makeQueryConnection() {
                    wrote = (try? await q.run("CREATE TABLE dataarm_shop.import_probe (a INT)")) != nil
                    await q.close()
                }
                check("import: the dataarm_ro connection cannot write (the server says no)", !wrote)
            }
            _ = await wc.disconnect(p.id)
        }

        // The old-file connection has DataArm's own password: the other program is not asked.
        if let p = legacy { await connectOnce(p, "old-style") }
        check("import: a connection with DataArm's own password never asks the other program", fake.exists == 0 && fake.reads == 0, "exists \(fake.exists), read \(fake.reads)")

        // First connect reads exactly once; the second connect does not read again.
        if let p = root {
            await connectOnce(p, "root, first connect")
            check("import: the first connect made exactly 1 read", fake.reads == 1, "reads \(fake.reads)")
            check("import: the password is now DataArm's own", secret(rootID) == "dataarm")
            await connectOnce(p, "root, second connect")
            check("import: the second connect made no new read", fake.reads == 1, "reads \(fake.reads)")
        }
        if let p = ro {
            await connectOnce(p, "read only, first connect")
            check("import: each connection reads its own item once", fake.reads == 2, "reads \(fake.reads)")
        }

        // A refusal: the exact message, and nothing saved.
        if let p = root {
            try? services.secrets.deletePassword(for: p.id)
            fake.refuse = true
            var message: String?
            do { try await wc.connectNow(p, forceReadOnly: false) } catch { message = error.dataArmMessage }
            check("import: a refused read fails with the exact message",
                  message == "macOS was not allowed to read this connection's saved password. Open the connection again and choose Allow, or type the password in Edit.", "\(String(describing: message))")
            check("import: a refused read saves nothing", secret(rootID) == nil && wc.live[p.id] == nil)
            fake.refuse = false
        }

        // A connection made by hand: the other program is looked at (silently) but never read.
        let readsBefore = fake.reads, existsBefore = fake.exists
        let byHand = ConnectionProfile(name: "By hand", host: "127.0.0.1", port: 33306, user: "root")
        try? await wc.connectNow(byHand, forceReadOnly: false)
        check("import: a hand-made connection with no password asks exists, never read",
              fake.exists == existsBefore + 1 && fake.reads == readsBefore, "exists \(fake.exists - existsBefore), reads \(fake.reads - readsBefore)")
        _ = await wc.disconnect(byHand.id)
    }

    private static func wait(_ seconds: Double = 8, until condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
