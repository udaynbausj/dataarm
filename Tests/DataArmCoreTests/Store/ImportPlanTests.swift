import Foundation
import Testing
@testable import DataArmCore

@Suite struct ImportPlanTests {
    static func profile(_ name: String, env: ConnectionEnvironment = .local) -> ConnectionProfile {
        ConnectionProfile(name: name, environment: env, host: "db.example.internal", user: "report")
    }
    static func found(_ profiles: [ConnectionProfile], skipped: [WorkbenchImport.Skipped] = [],
                      filePasswords: [UUID: String] = [:]) -> ImportCandidates {
        ImportCandidates(profiles: profiles, skipped: skipped, filePasswords: filePasswords)
    }
    static let wb = ImportSource.workbench()

    @Test func nothingFoundOffersChooseFileForWorkbench() {
        let p = ImportPlan.decide(source: Self.wb, found: Self.found([]), existing: [])
        #expect(p.title == "No MySQL Workbench connections found")
        #expect(p.text.contains("~/Library/Application Support/MySQL/Workbench/connections.xml"))
        #expect(p.buttons.map(\.title) == ["Choose File…", "Cancel"])
        #expect(p.buttons.first?.action == .chooseFile)
    }

    @Test func nothingFoundInDataGripHasOnlyOK() {
        let p = ImportPlan.decide(source: .dataGrip, found: Self.found([]), existing: [])
        #expect(p.title == "No DataGrip connections found")
        #expect(p.text == "DataArm looked in ~/DataGripProjects and ~/Library/Application Support/JetBrains.")
        #expect(p.buttons.map(\.title) == ["OK"])
    }

    @Test func chosenFileIsNamedInTheText() {
        let p = ImportPlan.decide(source: Self.wb, found: Self.found([]), existing: [], chosenFile: URL(fileURLWithPath: "/tmp/team/connections.xml"))
        #expect(p.text.contains("/tmp/team/connections.xml"))
    }

    @Test func onlySkippedExplainsWhy() {
        let s = [WorkbenchImport.Skipped(name: "a", reason: "local socket connections are not supported")]
        let p = ImportPlan.decide(source: Self.wb, found: Self.found([], skipped: s), existing: [])
        #expect(p.title == "Nothing to import from MySQL Workbench")
        #expect(p.text.contains("1 skipped: local socket connections are not supported."))
    }

    @Test func skippedAreGroupedByReason() {
        let s = ["x", "y"].map { WorkbenchImport.Skipped(name: $0, reason: "local socket connections are not supported") }
            + [WorkbenchImport.Skipped(name: "z", reason: "it has no host")]
        #expect(ImportPlan.skippedText(s) == "2 skipped: local socket connections are not supported. 1 skipped: it has no host.")
    }

    static let passwordNote = "DataArm does not read any password now. The first time you open a connection, macOS asks you once to let DataArm read that connection's password from %@. Choose Allow, and DataArm keeps its own copy."

    @Test func newOnesAskToImportAndCountReadOnly() {
        let list = [Self.profile("a"), Self.profile("b", env: .production)]
        let s = [WorkbenchImport.Skipped(name: "c", reason: "it has no host")]
        let p = ImportPlan.decide(source: Self.wb, found: Self.found(list, skipped: s), existing: [])
        #expect(p.title == "Import 2 connections from MySQL Workbench?")
        #expect(p.text.contains("1 production connection will be read-only."))
        #expect(p.text.contains("1 skipped: it has no host."))
        #expect(p.text.hasSuffix("\n\n" + String(format: Self.passwordNote, "MySQL Workbench")))
        #expect(p.buttons.map(\.title) == ["Import", "Cancel"])
        #expect(p.buttons.map(\.action) == [.importConnections, .close])
    }

    @Test func allAlreadyThereHasOnlyOK() {
        let list = [Self.profile("a")]
        let s = [WorkbenchImport.Skipped(name: "c", reason: "it has no host")]
        let p = ImportPlan.decide(source: Self.wb, found: Self.found(list, skipped: s), existing: [list[0].id])
        #expect(p.title == "Everything is already imported")
        #expect(p.text == "Found 1 MySQL connection in MySQL Workbench, and all of them are already in DataArm. 1 skipped: it has no host.")
        #expect(p.buttons.map(\.title) == ["OK"])
        #expect(p.buttons.first?.action == .close)
    }

    @Test func dataGripWording() {
        let list = [Self.profile("a"), Self.profile("b", env: .production)]
        let p = ImportPlan.decide(source: .dataGrip, found: Self.found(list), existing: [])
        #expect(p.title == "Import 2 connections from DataGrip?")
        #expect(p.text == "Found 2 MySQL connections; 2 are new. 1 production connection will be read-only.\n\n" + String(format: Self.passwordNote, "DataGrip"))
    }

    // MARK: perform

    static func store() -> ConnectionStore {
        ConnectionStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-plan-\(UUID().uuidString)"))
    }

    @Test func importMakesProductionReadOnlyAndReadsNoPassword() async throws {
        let list = [Self.profile("a"), Self.profile("b", env: .production)]
        let secrets = InMemorySecretStore()
        let store = Self.store()
        let o = try await ImportPlan.perform(.importConnections, source: Self.wb, found: Self.found(list), store: store, secrets: secrets)
        #expect(o?.added == 2)
        #expect(o?.message == "Imported 2 connections. Each password is read the first time you open that connection.")
        let saved = await store.profiles
        #expect(saved.first { $0.name == "b" }?.readOnly == true)
        #expect(saved.first { $0.name == "a" }?.readOnly == false)
        #expect(try secrets.password(for: list[0].id) == nil)
        let again = try await ImportPlan.perform(.importConnections, source: Self.wb, found: Self.found(list), store: store, secrets: secrets)
        #expect(again?.added == 0)
        #expect(again?.message == "Imported 0 connections.")
    }

    @Test func filePasswordsAreSavedOnlyForNewConnections() async throws {
        let a = Self.profile("a"), b = Self.profile("b")
        let secrets = InMemorySecretStore()
        try secrets.setPassword("mine", for: b.id)
        let store = Self.store()
        try await store.add(b)
        let f = Self.found([a, b], filePasswords: [a.id: "from-file", b.id: "from-file"])
        let o = try await ImportPlan.perform(.importConnections, source: Self.wb, found: f, store: store, secrets: secrets)
        #expect(o?.added == 1)
        #expect(try secrets.password(for: a.id) == "from-file")
        #expect(try secrets.password(for: b.id) == "mine")
    }

    @Test func closeAndChooseFileDoNothing() async throws {
        for a in [ImportPrompt.Action.close, .chooseFile] {
            let o = try await ImportPlan.perform(a, source: Self.wb, found: Self.found([Self.profile("a")]), store: Self.store(), secrets: InMemorySecretStore())
            #expect(o == nil)
        }
    }

    @Test func importersPointAtTheOtherProgramsItem() throws {
        let xml = """
        <data><value type="list" content-type="object" content-struct-name="db.mgmt.Connection">
        <value type="object" struct-name="db.mgmt.Connection" id="{6F0C2A10-1111-4222-8333-444455556666}">
        <link type="object" struct-name="db.mgmt.Driver" key="driver">com.mysql.rdbms.mysql.driver.native</link>
        <value type="string" key="name">x</value><value type="string" key="hostIdentifier">Mysql@h.example.internal:3306</value>
        <value type="dict" key="parameterValues"><value type="string" key="hostName">h.example.internal</value>
        <value type="int" key="port">3306</value><value type="string" key="userName">u1</value><value type="string" key="password">old</value></value>
        </value></value></data>
        """
        let r = WorkbenchImport.profiles(connections: Data(xml.utf8))
        let p = try #require(r.profiles.first)
        #expect(p.importedPassword == KeychainItem(service: "Mysql@h.example.internal:3306", account: "u1"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-wb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("connections.xml")
        try Data(xml.utf8).write(to: file)
        let found = ImportSource.workbench(defaultFile: file).find(nil)
        #expect(found.filePasswords == [p.id: "old"])
    }
}
