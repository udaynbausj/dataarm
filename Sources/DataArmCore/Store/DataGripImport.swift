import Foundation

/// Reads DataGrip data sources so a user can move over. Only MySQL, MariaDB and Aurora MySQL are kept.
///
/// What DataGrip writes (in a project's `.idea/` folder):
/// - `dataSources.xml`: one `<data-source name uuid>` per source with `<driver-ref>` and `<jdbc-url>`.
///   SSL and SSH settings, when set, are `<driver-properties><property name value/>` and
///   `<ssh-properties><enabled/><ssh-config-id/>`.
/// - `dataSources.local.xml`: the same sources (same uuid) with `<user-name>`. Passwords are not in
///   either file (they are in the system keychain) and we never read them.
/// - `sshConfigs.xml`: `<sshConfig id host port username keyPath .../>` that the sources point at.
public enum DataGripImport {
    /// Where DataGrip keeps data sources by default. Scanned recursively, read-only.
    public static var defaultSearchRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("DataGripProjects"),
            home.appendingPathComponent("Library/Application Support/JetBrains"),
        ]
    }

    /// Finds every `dataSources.xml` under the given folders.
    public static func findDataSourceFiles(in roots: [URL] = defaultSearchRoots) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                             options: [.skipsPackageDescendants]) else { continue }
            for case let url as URL in walker where url.lastPathComponent == "dataSources.xml" {
                found.append(url)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Finds every `sshConfigs.xml` under the given folders. DataGrip keeps SSH settings with the app
    /// (`DataGrip<version>/options/`), not with the project, so they are rarely next to `dataSources.xml`.
    public static func findSSHConfigFiles(in roots: [URL] = defaultSearchRoots) -> [URL] {
        var found: [URL] = []
        let fm = FileManager.default
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                             options: [.skipsPackageDescendants]) else { continue }
            for case let url as URL in walker where url.lastPathComponent == "sshConfigs.xml" {
                found.append(url)
            }
        }
        // Sorted, so a newer DataGrip version's file is read last and wins.
        return found.sorted { $0.path < $1.path }
    }

    /// Reads one `dataSources.xml` and its neighbour `dataSources.local.xml`. SSH settings come from the
    /// `sshConfigs.xml` next to it and from `sshConfigFiles`.
    /// Sources with the same DataGrip uuid found twice are returned once.
    public static func profiles(fromFiles urls: [URL], sshConfigFiles: [URL] = []) -> [ConnectionProfile] {
        var out: [ConnectionProfile] = []
        var seen = Set<UUID>()
        let shared = sshConfigFiles.compactMap { try? Data(contentsOf: $0) }
        for url in urls {
            guard let main = try? Data(contentsOf: url) else { continue }
            let dir = url.deletingLastPathComponent()
            let local = try? Data(contentsOf: dir.appendingPathComponent("dataSources.local.xml"))
            let ssh = try? Data(contentsOf: dir.appendingPathComponent("sshConfigs.xml"))
            for p in profiles(dataSources: main, local: local, sshConfigs: ssh, moreSSHConfigs: shared)
            where seen.insert(p.id).inserted {
                out.append(p)
            }
        }
        return out
    }

    public static func profiles(dataSources: Data, local: Data? = nil, sshConfigs: Data? = nil,
                                moreSSHConfigs: [Data] = []) -> [ConnectionProfile] {
        guard let root = XMLNode.parse(dataSources) else { return [] }
        let localRoot = local.flatMap(XMLNode.parse)
        // The file next to the data sources is read last, so it wins.
        let sshRoots = (moreSSHConfigs + [sshConfigs].compactMap { $0 }).compactMap(XMLNode.parse)

        var users: [String: String] = [:]
        for ds in localRoot?.all("data-source") ?? [] {
            if let uuid = ds.attributes["uuid"], let u = ds.child("user-name")?.text, !u.isEmpty { users[uuid] = u }
        }
        var tunnels: [String: SSHTunnelConfig] = [:]
        for c in sshRoots.flatMap({ $0.all("sshConfig") }) {
            guard let id = c.attributes["id"], let host = c.attributes["host"], !host.isEmpty else { continue }
            tunnels[id] = SSHTunnelConfig(
                host: host,
                port: Int(c.attributes["port"] ?? "") ?? 22,
                user: c.attributes["username"] ?? "",
                keyPath: c.attributes["keyPath"].flatMap { $0.isEmpty ? nil : expandHome($0) })
        }

        var result: [ConnectionProfile] = []
        for ds in root.all("data-source") {
            guard let rawName = ds.attributes["name"], let url = ds.child("jdbc-url")?.text else { continue }
            let name = rawName.trimmingCharacters(in: .whitespaces)
            let driver = ds.child("driver-ref")?.text.lowercased() ?? ""
            guard isMySQLFamily(driver: driver, url: url), let target = parseJDBC(url) else { continue }

            let uuid = ds.attributes["uuid"]
            let user = ds.child("user-name")?.text.nilIfEmpty ?? uuid.flatMap { users[$0] } ?? "root"

            var props: [String: String] = target.query
            for p in ds.all("property") {
                if let k = p.attributes["name"], let v = p.attributes["value"] { props[k] = v }
            }

            var tunnel: SSHTunnelConfig?
            if let sp = ds.child("ssh-properties"), sp.child("enabled")?.text.lowercased() == "true" {
                for id in sp.children(named: "ssh-config-id").map(\.text) {
                    if let t = tunnels[id] { tunnel = t; break }
                }
            }

            let (env, color) = guessEnvironment(name: name, host: target.host)
            result.append(ConnectionProfile(
                id: uuid.flatMap(UUID.init(uuidString:)) ?? UUID(),
                name: name,
                environment: env,
                color: color,
                host: target.host,
                port: target.port,
                user: user,
                database: target.database,
                tls: tlsMode(props),
                ssh: tunnel))
        }
        return result
    }

    // MARK: Pieces (internal for tests)

    static func isMySQLFamily(driver: String, url: String) -> Bool {
        let u = url.lowercased()
        if driver.contains("postgres") || driver.contains("cassandra") { return false }
        return driver.contains("mysql") || driver.contains("mariadb") || u.hasPrefix("jdbc:mysql") || u.hasPrefix("jdbc:mariadb")
    }

    struct JDBCTarget: Equatable {
        var host: String
        var port: Int
        var database: String?
        var query: [String: String]
    }

    /// `jdbc:mysql://host:3306/db?x=y`, also `jdbc:mysql:aws://…`, `jdbc:mariadb://…`, `jdbc:mysql:replication://a,b/db`.
    static func parseJDBC(_ url: String) -> JDBCTarget? {
        guard url.lowercased().hasPrefix("jdbc:"), let slashes = url.range(of: "//") else { return nil }
        var rest = String(url[slashes.upperBound...])
        var query: [String: String] = [:]
        if let q = rest.firstIndex(of: "?") {
            for pair in rest[rest.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { query[kv[0].removingPercentEncoding ?? kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
            }
            rest = String(rest[..<q])
        }
        var authority = rest
        var database: String?
        if let slash = rest.firstIndex(of: "/") {
            authority = String(rest[..<slash])
            let db = String(rest[rest.index(after: slash)...])
            database = db.isEmpty ? nil : (db.removingPercentEncoding ?? db)
        }
        // Drop credentials and take the first host of a list.
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        if let comma = authority.firstIndex(of: ",") { authority = String(authority[..<comma]) }
        var host = authority
        var port = 3306
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = authority[authority.index(after: close)...]
            if after.hasPrefix(":"), let p = Int(after.dropFirst()) { port = p }
        } else if let colon = authority.lastIndex(of: ":") {
            host = String(authority[..<colon])
            if let p = Int(authority[authority.index(after: colon)...]) { port = p }
        }
        if host.isEmpty { host = "127.0.0.1" }
        return JDBCTarget(host: host, port: port, database: database, query: query)
    }

    /// Looks at `useSSL`, `sslMode`, `ssl.mode` and `ssl-mode` in any spelling.
    static func tlsMode(_ props: [String: String]) -> TLSMode {
        var useSSL: Bool?
        var mode: String?
        for (k, v) in props {
            switch k.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ".", with: "") {
            case "usessl": useSSL = ["true", "yes", "1"].contains(v.lowercased())
            case "sslmode": mode = v.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
            default: break
            }
        }
        switch mode {
        case "disabled", "disable": return .disabled
        case "required", "require": return .required
        case "verifyca", "verifyidentity", "verifyfull": return .verifyFull
        case "preferred", "prefer": return .preferred
        default: break
        }
        if useSSL == false { return .disabled }
        if useSSL == true { return .required }
        return .preferred
    }

    /// Guesses from the words in the name, then the host. The name is the user's own label, so it wins.
    /// A remote host with no hint counts as production: wrongly locking a dev database costs one click,
    /// wrongly leaving production writable can cost data.
    static func guessEnvironment(name: String, host: String) -> (ConnectionEnvironment, ColorTag) {
        for text in [name, host] {
            let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            // Whole words only, so "device" is not "dev" and "latest" is not "test".
            func has(_ list: Set<String>) -> Bool { words.contains { list.contains($0) } }
            if has(["stage", "staging", "stg", "gamma", "preprod", "uat", "qa"]) { return (.staging, .orange) }
            if has(["prod", "production", "live"]) { return (.production, .red) }
            if has(["local", "localhost"]) { return (.local, .gray) }
            if has(["dev", "devo", "development", "test", "testing", "sandbox"]) { return (.development, .blue) }
        }
        if isThisMac(host) { return (.local, .gray) }
        return (.production, .red)
    }

    static func isThisMac(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h == "::1" || h.hasPrefix("127.") || h == "0.0.0.0" || h.hasSuffix(".local")
            || h == "host.docker.internal"
    }

    static func expandHome(_ path: String) -> String {
        path.replacingOccurrences(of: "$USER_HOME$", with: "~")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Tiny XML tree

/// Just enough XML to read DataGrip files. Foundation's `XMLParser` is event based; this builds a tree.
final class XMLNode: NSObject, XMLParserDelegate {
    var name = ""
    var attributes: [String: String] = [:]
    var text = ""
    var children: [XMLNode] = []
    private weak var parent: XMLNode?
    private var current: XMLNode?

    static func parse(_ data: Data) -> XMLNode? {
        let holder = XMLNode()
        holder.current = holder
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = holder
        guard parser.parse() else { return nil }
        return holder.children.first
    }

    func child(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    func children(named name: String) -> [XMLNode] { children.filter { $0.name == name } }

    /// Every descendant with this element name.
    func all(_ name: String) -> [XMLNode] {
        var out: [XMLNode] = []
        for c in children {
            if c.name == name { out.append(c) }
            out.append(contentsOf: c.all(name))
        }
        return out
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let node = XMLNode()
        node.name = elementName
        node.attributes = attributeDict
        node.parent = current
        current?.children.append(node)
        current = node
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        current?.text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        current?.text = current?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        current = current?.parent
    }
}
