import Foundation
import Testing
@testable import DataArmCore

/// Fixtures are made up (example hosts, invented users) but follow the layout of a real Workbench file.
@Suite struct WorkbenchImportTests {
    /// One connection. `params` are `key=value` lines turned into `<value>` elements.
    static func conn(id: String? = "778834b2-97f3-11eb-948b-0242ac190003", name: String = "shop",
                     driver: String = "com.mysql.rdbms.mysql.driver.native", hostIdentifier: String? = nil,
                     _ params: [(String, String, String)]) -> String {
        let idAttr = id.map { " id=\"\($0)\"" } ?? ""
        let hi = hostIdentifier.map { "<value type=\"string\" key=\"hostIdentifier\">\($0)</value>" } ?? ""
        let ps = params.map { "<value type=\"\($0.0)\" key=\"\($0.1)\">\($0.2)</value>" }.joined(separator: "\n")
        return """
        <value type="object" struct-name="db.mgmt.Connection"\(idAttr) struct-checksum="0x96ba47d8">
          <link type="object" struct-name="db.mgmt.Driver" key="driver">\(driver)</link>
          \(hi)
          <value type="int" key="isDefault">0</value>
          <value _ptr_="0x14bfc00" type="dict" key="modules"/>
          <value _ptr_="0x14bfc90" type="dict" key="parameterValues">
          \(ps)
          </value>
          <value type="string" key="name">\(name)</value>
        </value>
        """
    }

    static func file(_ conns: String...) -> Data {
        Data("""
        <?xml version="1.0"?>
        <data grt_format="2.0">
          <value _ptr_="0x1114540" type="list" content-type="object" content-struct-name="db.mgmt.Connection">
          \(conns.joined(separator: "\n"))
          </value>
        </data>
        """.utf8)
    }

    static let tcp: [(String, String, String)] = [
        ("string", "hostName", "db.example.internal"), ("int", "port", "3307"), ("string", "userName", "report"),
    ]
    static func one(_ c: String) -> WorkbenchImport.Entry? { WorkbenchImport.profiles(connections: file(c)).entries.first }

    // MARK: the real sample

    @Test func realSampleParsesToTheExpectedProfile() {
        let sample = Data("""
        <?xml version="1.0"?>
        <data grt_format="2.0">
          <value _ptr_="0x1114540" type="list" content-type="object" content-struct-name="db.mgmt.Connection">
            <value type="object" struct-name="db.mgmt.Connection" id="778834b2-97f3-11eb-948b-0242ac190003" struct-checksum="0x96ba47d8">
              <link type="object" struct-name="db.mgmt.Driver" key="driver">com.mysql.rdbms.mysql.driver.native</link>
              <value type="string" key="hostIdentifier">Mysql@127.0.0.1:3306</value>
              <value type="int" key="isDefault">0</value>
              <value _ptr_="0x14bfc00" type="dict" key="modules"/>
              <value _ptr_="0x14bfc90" type="dict" key="parameterValues">
                <value type="string" key="SQL_MODE"></value>
                <value type="string" key="hostName">127.0.0.1</value>
                <value type="string" key="password"></value>
                <value type="int" key="port">3306</value>
                <value type="string" key="schema"></value>
                <value type="string" key="sslCA"></value>
                <value type="string" key="sslCert"></value>
                <value type="string" key="sslCipher"></value>
                <value type="string" key="sslKey"></value>
                <value type="int" key="useSSL">1</value>
                <value type="string" key="userName">admin</value>
              </value>
              <value type="string" key="name">admin</value>
            </value>
          </value>
        </data>
        """.utf8)
        let r = WorkbenchImport.profiles(connections: sample)
        #expect(r.skipped.isEmpty && r.entries.count == 1)
        let e = r.entries[0]
        #expect(e.profile == ConnectionProfile(
            id: UUID(uuidString: "778834b2-97f3-11eb-948b-0242ac190003")!, name: "admin", group: nil,
            environment: .local, color: .gray, host: "127.0.0.1", port: 3306, user: "admin",
            database: nil, tls: .preferred, ssh: nil, readOnly: false,
            importedPassword: KeychainItem(service: "Mysql@127.0.0.1:3306", account: "admin")))
        #expect(e.passwordService == "Mysql@127.0.0.1:3306" && e.passwordAccount == "admin" && e.filePassword == nil)
    }

    // MARK: kinds

    @Test func tcpKeepsHostPortUserSchema() {
        let e = Self.one(Self.conn(Self.tcp + [("string", "schema", "shop")]))!
        #expect(e.profile.host == "db.example.internal" && e.profile.port == 3307)
        #expect(e.profile.user == "report" && e.profile.database == "shop" && e.profile.ssh == nil)
    }

    @Test func sshWithPortAndKey() {
        let c = Self.conn(driver: "com.mysql.rdbms.mysql.driver.native_sshtun", hostIdentifier: "Mysql@db.example.internal:3307@bastion.example.com:2222",
                          Self.tcp + [("string", "sshHost", "bastion.example.com:2222"), ("string", "sshUserName", "jump"),
                                      ("string", "sshKeyFile", "/keys/id.pem"), ("string", "sshPassword", "")])
        let e = Self.one(c)!
        #expect(e.profile.ssh == SSHTunnelConfig(host: "bastion.example.com", port: 2222, user: "jump", keyPath: "/keys/id.pem"))
        #expect(e.passwordService == "Mysql@db.example.internal:3307@bastion.example.com:2222")
    }

    @Test func sshWithoutPortOrKeyAndKeyHomeIsExpanded() {
        let bare = Self.one(Self.conn(driver: "com.mysql.rdbms.mysql.driver.native_sshtun",
                                      Self.tcp + [("string", "sshHost", "bastion.example.com"), ("string", "sshUserName", "jump"),
                                                  ("string", "sshKeyFile", "")]))!
        #expect(bare.profile.ssh == SSHTunnelConfig(host: "bastion.example.com", port: 22, user: "jump", keyPath: nil))
        let tilde = Self.one(Self.conn(driver: "com.mysql.rdbms.mysql.driver.native_sshtun",
                                       Self.tcp + [("string", "sshHost", "bastion.example.com"), ("string", "sshKeyFile", "~/.ssh/id")]))!
        #expect(tilde.profile.ssh?.keyPath == NSHomeDirectory() + "/.ssh/id")
    }

    @Test func socketAndLDAPAreSkippedWithAReason() {
        let socket = Self.conn(name: "local one", driver: "com.mysql.rdbms.mysql.driver.native_socket",
                               [("string", "socket", "/tmp/mysql.sock"), ("string", "userName", "root")])
        let ldap = Self.conn(id: "A", name: "ldap one", driver: "com.mysql.rdbms.mysql.driver.ldap_user_password", Self.tcp)
        let kerb = Self.conn(id: "B", name: "kerb one", driver: "com.mysql.rdbms.mysql.driver.ldap_sasl_kerberos", Self.tcp)
        let nohost = Self.conn(id: "C", name: "empty one", [("string", "userName", "root")])
        let r = WorkbenchImport.profiles(connections: Self.file(socket, ldap, kerb, nohost))
        #expect(r.entries.isEmpty)
        #expect(r.skipped.map(\.name) == ["local one", "ldap one", "kerb one", "empty one"])
        #expect(r.skipped[0].reason == "local socket connections are not supported")
        #expect(r.skipped[1].reason.contains("LDAP") && r.skipped[2].reason.contains("Kerberos"))
        #expect(r.skipped[3].reason == "it has no host")
    }

    // MARK: TLS

    @Test func useSSLValues() {
        for (value, want) in [("0", TLSMode.disabled), ("1", .preferred), ("2", .required), ("3", .verifyFull), ("4", .verifyFull)] {
            #expect(Self.one(Self.conn(Self.tcp + [("int", "useSSL", value)]))?.profile.tls == want, "useSSL \(value)")
        }
        #expect(Self.one(Self.conn(Self.tcp))?.profile.tls == .preferred)
    }

    // MARK: names and groups

    @Test func namesAndGroups() {
        let a = Self.one(Self.conn(name: "Team / orders db ", Self.tcp))!.profile
        #expect(a.group == "Team" && a.name == "orders db")
        let b = Self.one(Self.conn(name: "A/B/C", Self.tcp))!.profile
        #expect(b.group == "A" && b.name == "B/C")
        let c = Self.one(Self.conn(name: "R&amp;D/Tom &amp; Jerry", Self.tcp))!.profile
        #expect(c.group == "R&D" && c.name == "Tom & Jerry")
        let d = Self.one(Self.conn(name: "", Self.tcp))!.profile
        #expect(d.name == "report@db.example.internal" && d.group == nil)
        let e = Self.one(Self.conn(name: "Team/", Self.tcp))!.profile
        #expect(e.group == "Team" && e.name == "report@db.example.internal")
    }

    // MARK: ids

    @Test func idsInAnyShape() {
        let want = UUID(uuidString: "778834B2-97F3-11EB-948B-0242AC190003")!
        for id in ["778834b2-97f3-11eb-948b-0242ac190003", "778834B2-97F3-11EB-948B-0242AC190003", "{778834B2-97F3-11EB-948B-0242AC190003}"] {
            #expect(Self.one(Self.conn(id: id, Self.tcp))?.profile.id == want, "\(id)")
        }
    }

    @Test func nonUUIDIdIsStable() {
        let c = Self.conn(id: "not-a-uuid-123", Self.tcp)
        let a = Self.one(c)!.profile.id, b = Self.one(c)!.profile.id
        #expect(a == b)
        #expect(Self.one(Self.conn(id: "other-id", Self.tcp))!.profile.id != a)
    }

    @Test func missingIdIsBuiltFromNameHostPortUser() {
        let c = Self.conn(id: nil, Self.tcp)
        let a = Self.one(c)!.profile.id
        #expect(a == Self.one(c)!.profile.id)
        #expect(Self.one(Self.conn(id: nil, name: "other", Self.tcp))!.profile.id != a)
    }

    @Test func sameFileTwiceGivesSameIds() {
        let data = Self.file(Self.conn(id: "x1", Self.tcp), Self.conn(id: nil, name: "n2", Self.tcp), Self.conn(Self.tcp))
        let a = WorkbenchImport.profiles(connections: data).profiles.map(\.id)
        let b = WorkbenchImport.profiles(connections: data).profiles.map(\.id)
        #expect(a.count == 3 && a == b)
    }

    // MARK: old files and missing keys

    @Test func oldKeysAndPlainTextPassword() {
        let e = Self.one(Self.conn([("string", "host", "old.example.internal"), ("string", "username", "olduser"),
                                     ("string", "password", "s3cret")]))!
        #expect(e.profile.host == "old.example.internal" && e.profile.user == "olduser")
        #expect(e.filePassword == "s3cret" && e.passwordAccount == "olduser")
        let json = String(data: try! JSONEncoder().encode(e.profile), encoding: .utf8)!
        #expect(!json.contains("s3cret"))
    }

    @Test func missingPortSchemaUserAndIdentifier() {
        let e = Self.one(Self.conn([("string", "hostName", "db.example.internal")]))!
        #expect(e.profile.port == 3306 && e.profile.database == nil && e.profile.user == "root")
        #expect(e.passwordService == "Mysql@db.example.internal:3306" && e.passwordAccount == "root")
    }

    @Test func missingIdentifierOnSSHIsBuiltFromTheTemplate() {
        let e = Self.one(Self.conn(driver: "com.mysql.rdbms.mysql.driver.native_sshtun",
                                   Self.tcp + [("string", "sshHost", "bastion.example.com:2222")]))!
        #expect(e.passwordService == "Mysql@db.example.internal:3307@bastion.example.com:2222")
    }

    @Test func environmentIsGuessedLikeDataGrip() {
        let e = Self.one(Self.conn(name: "shop prod", Self.tcp))!.profile
        #expect(e.environment == .production && e.color == .red && !e.readOnly)
    }

    // MARK: bad input

    @Test func junkEmptyAndNoConnections() {
        #expect(WorkbenchImport.profiles(connections: Data("not xml <<<".utf8)) == .init())
        #expect(WorkbenchImport.profiles(connections: Data()) == .init())
        #expect(WorkbenchImport.profiles(connections: Self.file()) == .init())
        #expect(WorkbenchImport.profiles(fromFile: URL(fileURLWithPath: "/nonexistent/connections.xml")) == .init())
    }

    @Test func splitHostPortCases() {
        #expect(WorkbenchImport.splitHostPort("a.example.com") == ("a.example.com", 22))
        #expect(WorkbenchImport.splitHostPort("a.example.com:2200") == ("a.example.com", 2200))
        #expect(WorkbenchImport.splitHostPort("a.example.com:x") == ("a.example.com:x", 22))
        #expect(WorkbenchImport.splitHostPort("[::1]:2200") == ("::1", 2200))
    }
}
