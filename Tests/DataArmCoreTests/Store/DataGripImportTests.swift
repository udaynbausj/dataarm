import Foundation
import Testing
@testable import DataArmCore

/// Fixtures are made up (example.test hosts, invented users) but follow the real file layout.
@Suite struct DataGripImportTests {
    static let uuidA = "11111111-1111-4111-8111-111111111111"
    static let uuidB = "22222222-2222-4222-8222-222222222222"
    static let uuidC = "33333333-3333-4333-8333-333333333333"
    static let uuidD = "44444444-4444-4444-8444-444444444444"
    static let uuidE = "55555555-5555-4555-8555-555555555555"
    static let sshID = "99999999-9999-4999-8999-999999999999"

    let main = """
    <?xml version="1.0" encoding="UTF-8"?>
    <project version="4">
      <component name="DataSourceManagerImpl" format="xml" multifile-model="true">
        <data-source source="LOCAL" name="shop prod" uuid="\(uuidA)">
          <driver-ref>mysql.8</driver-ref>
          <synchronize>true</synchronize>
          <jdbc-driver>com.mysql.cj.jdbc.Driver</jdbc-driver>
          <jdbc-url>jdbc:mysql://db-prod.example.test:3307/shop</jdbc-url>
          <working-dir>$ProjectFileDir$</working-dir>
        </data-source>
        <data-source source="LOCAL" name="local dev" uuid="\(uuidB)">
          <driver-ref>mysql.8</driver-ref>
          <jdbc-url>jdbc:mysql://127.0.0.1:33306/</jdbc-url>
        </data-source>
        <data-source source="LOCAL" name="reports pg" uuid="\(uuidC)">
          <driver-ref>postgresql</driver-ref>
          <jdbc-url>jdbc:postgresql://pg.example.test:5432/reports</jdbc-url>
        </data-source>
        <data-source source="LOCAL" name="aurora" uuid="\(uuidD)">
          <driver-ref>mysql_aurora.aws_wrapper</driver-ref>
          <jdbc-url>jdbc:mysql:aws://cluster.example.test:3306/app?useSSL=false</jdbc-url>
        </data-source>
        <data-source source="LOCAL" name="tunnelled staging" uuid="\(uuidE)">
          <driver-ref>mysql.8</driver-ref>
          <jdbc-url>jdbc:mysql://10.0.0.5/stage_db?sslMode=VERIFY_IDENTITY&amp;x=1</jdbc-url>
          <ssh-properties>
            <enabled>true</enabled>
            <ssh-config-id>\(sshID)</ssh-config-id>
          </ssh-properties>
        </data-source>
        <data-source source="LOCAL" name="cassandra" uuid="66666666-6666-4666-8666-666666666666">
          <driver-ref>cassandra</driver-ref>
          <jdbc-url>jdbc:cassandra://c.example.test:9042</jdbc-url>
        </data-source>
      </component>
    </project>
    """

    let local = """
    <?xml version="1.0" encoding="UTF-8"?>
    <project version="4">
      <component name="dataSourceStorageLocal" created-in="PY-1">
        <data-source name="shop prod" uuid="\(uuidA)">
          <database-info product="MySQL" version="8.0" jdbc-version="4.2" driver-name="MySQL Connector/J" dbms="MYSQL" />
          <secret-storage>master_key</secret-storage>
          <user-name>report_reader</user-name>
          <schema-mapping />
        </data-source>
        <data-source name="local dev" uuid="\(uuidB)">
          <user-name>root</user-name>
        </data-source>
        <data-source name="tunnelled staging" uuid="\(uuidE)">
          <user-name>stage_user</user-name>
        </data-source>
      </component>
    </project>
    """

    let ssh = """
    <?xml version="1.0" encoding="UTF-8"?>
    <project version="4">
      <component name="SshConfigs">
        <configs>
          <sshConfig authType="KEY_PAIR" host="bastion.example.test" id="\(sshID)" keyPath="$USER_HOME$/.ssh/stage.pem" port="2222" customName="bastion" nameFormat="DESCRIPTOR" username="jump" useOpenSSHConfig="true" />
        </configs>
      </component>
    </project>
    """

    func parse() -> [ConnectionProfile] {
        DataGripImport.profiles(dataSources: Data(main.utf8), local: Data(local.utf8), sshConfigs: Data(ssh.utf8))
    }

    @Test func keepsOnlyMySQLFamily() {
        #expect(parse().map(\.name) == ["shop prod", "local dev", "aurora", "tunnelled staging"])
    }

    @Test func readsHostPortDatabaseUser() throws {
        let p = try #require(parse().first { $0.name == "shop prod" })
        #expect(p.host == "db-prod.example.test" && p.port == 3307 && p.database == "shop" && p.user == "report_reader")
        #expect(p.id == UUID(uuidString: Self.uuidA))
        #expect(p.ssh == nil)
        #expect(p.tls == .preferred)
    }

    @Test func defaultsWhenPartsAreMissing() throws {
        let p = try #require(parse().first { $0.name == "local dev" })
        #expect(p.host == "127.0.0.1" && p.port == 33306 && p.database == nil && p.user == "root")
        #expect(p.environment == .local)
    }

    @Test func auroraWrapperUrlAndUseSSLFalse() throws {
        let p = try #require(parse().first { $0.name == "aurora" })
        #expect(p.host == "cluster.example.test" && p.port == 3306 && p.database == "app")
        #expect(p.tls == .disabled)
        #expect(p.user == "root")   // not in the local file: default
    }

    @Test func sshAndSslMode() throws {
        let p = try #require(parse().first { $0.name == "tunnelled staging" })
        #expect(p.host == "10.0.0.5" && p.port == 3306 && p.database == "stage_db")
        #expect(p.tls == .verifyFull)
        #expect(p.user == "stage_user")
        #expect(p.ssh == SSHTunnelConfig(host: "bastion.example.test", port: 2222, user: "jump", keyPath: "~/.ssh/stage.pem"))
        #expect(p.environment == .staging)
    }

    @Test func environmentGuessFromName() {
        #expect(parse().first { $0.name == "shop prod" }?.environment == .production)
        #expect(parse().first { $0.name == "shop prod" }?.color == .red)
    }

    @Test func environmentGuess() {
        func env(_ name: String, _ host: String) -> ConnectionEnvironment { DataGripImport.guessEnvironment(name: name, host: host).0 }
        // A remote host with no hint is treated as production, the safe side.
        #expect(env("Orders", "orders.abc123.rds.example.com") == .production)
        #expect(env("Orders Read Replica", "orders-replica.example.com") == .production)
        #expect(env("Shop Prod - Cleanup", "shop.example.com") == .production)
        #expect(env("Stage DB", "stage-db.example.com") == .staging)
        #expect(env("Gamma Master", "gamma-master.example.com") == .staging)
        #expect(env("Preprod", "db.example.com") == .staging)
        #expect(env("Devo Master DB", "devo-master.example.com") == .development)
        #expect(env("Orders", "orders-dev.example.com") == .development)
        #expect(env("Local", "localhost") == .local)
        #expect(env("Anything", "127.0.0.1") == .local)
        // The name wins over the host.
        #expect(env("Prod through a tunnel", "localhost") == .production)
        // Whole words only.
        #expect(env("Device latest", "db.example.com") == .production)
    }

    @Test func sshConfigKeptWithTheAppIsFound() throws {
        let ps = DataGripImport.profiles(dataSources: Data(main.utf8), local: Data(local.utf8), moreSSHConfigs: [Data(ssh.utf8)])
        let p = try #require(ps.first { $0.name == "tunnelled staging" })
        #expect(p.ssh?.host == "bastion.example.test")
    }

    @Test func nameIsTrimmed() {
        let xml = main.replacingOccurrences(of: "name=\"shop prod\"", with: "name=\"shop prod \"")
        #expect(DataGripImport.profiles(dataSources: Data(xml.utf8)).contains { $0.name == "shop prod" })
    }

    @Test func importedProfilesAreNotReadOnlyByGuess() {
        // We guess the environment badge from the name, but never lock or unlock writes on a guess.
        #expect(parse().allSatisfy { !$0.readOnly })
    }

    @Test func worksWithoutTheNeighbourFiles() {
        let ps = DataGripImport.profiles(dataSources: Data(main.utf8))
        #expect(ps.count == 4)
        #expect(ps.allSatisfy { $0.user == "root" })
        #expect(ps.first { $0.name == "tunnelled staging" }?.ssh == nil)   // cannot resolve the tunnel id
    }

    @Test func userNameInMainFileWins() throws {
        let xml = """
        <project><component><data-source name="x" uuid="\(Self.uuidA)"><driver-ref>mysql.8</driver-ref>
        <jdbc-url>jdbc:mysql://h/db</jdbc-url><user-name>inline</user-name></data-source></component></project>
        """
        #expect(DataGripImport.profiles(dataSources: Data(xml.utf8)).first?.user == "inline")
    }

    @Test func driverPropertiesSetTLS() {
        func tls(_ props: String) -> TLSMode {
            let xml = """
            <project><component><data-source name="x" uuid="\(Self.uuidA)"><driver-ref>mysql.8</driver-ref>
            <jdbc-url>jdbc:mysql://h/db</jdbc-url><driver-properties>\(props)</driver-properties></data-source></component></project>
            """
            return DataGripImport.profiles(dataSources: Data(xml.utf8)).first!.tls
        }
        #expect(tls("") == .preferred)
        #expect(tls("<property name=\"useSSL\" value=\"true\"/>") == .required)
        #expect(tls("<property name=\"useSSL\" value=\"false\"/>") == .disabled)
        #expect(tls("<property name=\"sslMode\" value=\"REQUIRED\"/>") == .required)
        #expect(tls("<property name=\"ssl.mode\" value=\"verify-ca\"/>") == .verifyFull)
        #expect(tls("<property name=\"sslMode\" value=\"DISABLED\"/>") == .disabled)
        #expect(tls("<property name=\"useSSL\" value=\"true\"/><property name=\"sslMode\" value=\"PREFERRED\"/>") == .preferred)
    }

    @Test func disabledSSHBlockIsIgnored() throws {
        let xml = """
        <project><component><data-source name="x" uuid="\(Self.uuidE)"><driver-ref>mysql.8</driver-ref>
        <jdbc-url>jdbc:mysql://h/db</jdbc-url><ssh-properties><enabled>false</enabled><ssh-config-id>\(Self.sshID)</ssh-config-id></ssh-properties>
        </data-source></component></project>
        """
        let p = DataGripImport.profiles(dataSources: Data(xml.utf8), sshConfigs: Data(ssh.utf8)).first
        #expect(p?.ssh == nil)
    }

    @Test(arguments: [
        ("jdbc:mysql://h:3307/db", "h", 3307, "db"),
        ("jdbc:mysql://h/db", "h", 3306, "db"),
        ("jdbc:mysql://h", "h", 3306, nil),
        ("jdbc:mysql://h/", "h", 3306, nil),
        ("jdbc:mysql:///db", "127.0.0.1", 3306, "db"),
        ("jdbc:mysql://u:p@h:1/db", "h", 1, "db"),
        ("jdbc:mysql://[::1]:3310/db", "::1", 3310, "db"),
        ("jdbc:mysql://[::1]/db", "::1", 3306, "db"),
        ("jdbc:mariadb://m.example.test:3306/x", "m.example.test", 3306, "x"),
        ("jdbc:mysql:replication://a:1,b:2/db", "a", 1, "db"),
        ("jdbc:mysql://h/my%20db?useSSL=true", "h", 3306, "my db"),
        ("jdbc:mysql://h:notaport/db", "h", 3306, "db"),
    ])
    func jdbcUrls(_ url: String, _ host: String, _ port: Int, _ db: String?) throws {
        let t = try #require(DataGripImport.parseJDBC(url))
        #expect(t.host == host && t.port == port && t.database == db)
    }

    @Test func badInputGivesNothingAndDoesNotCrash() {
        #expect(DataGripImport.parseJDBC("not a url") == nil)
        #expect(DataGripImport.profiles(dataSources: Data("<<<not xml".utf8)).isEmpty)
        #expect(DataGripImport.profiles(dataSources: Data()).isEmpty)
        #expect(DataGripImport.profiles(dataSources: Data("<project/>".utf8)).isEmpty)
        let noURL = "<project><data-source name=\"x\" uuid=\"\(Self.uuidA)\"><driver-ref>mysql.8</driver-ref></data-source></project>"
        #expect(DataGripImport.profiles(dataSources: Data(noURL.utf8)).isEmpty)
    }

    @Test func missingOrBadUuidStillWorks() {
        let xml = "<project><data-source name=\"x\"><driver-ref>mysql.8</driver-ref><jdbc-url>jdbc:mysql://h/db</jdbc-url></data-source></project>"
        #expect(DataGripImport.profiles(dataSources: Data(xml.utf8)).count == 1)
    }

    @Test func readsFilesFromDiskAndDedupes() throws {
        let root = tempDir()
        for sub in ["proj1/.idea", "proj2/.idea"] {
            let dir = root.appendingPathComponent(sub)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(main.utf8).write(to: dir.appendingPathComponent("dataSources.xml"))
            try Data(local.utf8).write(to: dir.appendingPathComponent("dataSources.local.xml"))
            try Data(ssh.utf8).write(to: dir.appendingPathComponent("sshConfigs.xml"))
        }
        // An unrelated file with a similar name is not picked up.
        try Data("x".utf8).write(to: root.appendingPathComponent("dataSources.xml.bak"))
        let files = DataGripImport.findDataSourceFiles(in: [root, root.appendingPathComponent("does-not-exist")])
        #expect(files.count == 2)
        let ps = DataGripImport.profiles(fromFiles: files)
        #expect(ps.count == 4)   // same uuids in both projects: once
        #expect(ps.first { $0.name == "shop prod" }?.user == "report_reader")
    }

    @Test func importIsIdempotentThroughTheStore() async throws {
        let store = ConnectionStore(directory: tempDir())
        let first = try await store.addIfMissing(parse())
        let second = try await store.addIfMissing(parse())
        #expect(first == 4 && second == 0)
    }
}
