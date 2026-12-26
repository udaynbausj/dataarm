import Foundation

/// Reads MySQL Workbench connections so a user can move over.
///
/// Workbench writes one `connections.xml` (in `~/Library/Application Support/MySQL/Workbench/`). Each
/// connection is a `<value struct-name="db.mgmt.Connection">` with a `<link key="driver">` and a
/// `<value type="dict" key="parameterValues">` of `<value key="...">` settings. Keys are only written when
/// set, so any of them can be missing. Passwords are not in the file (they are in the Keychain), except
/// in very old files.
public enum WorkbenchImport {
    public static var defaultFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MySQL/Workbench/connections.xml")
    }

    /// One kept connection and what is needed to find its password later.
    public struct Entry: Equatable, Sendable {
        public var profile: ConnectionProfile
        /// Keychain service and account Workbench used for the password.
        public var passwordService: String
        public var passwordAccount: String
        /// Set only when an old file held the password as plain text. Never put it in the profile; the import saves it in Keychain.
        public var filePassword: String?
    }

    /// A connection we could not take, with a reason fit to show.
    public struct Skipped: Equatable, Sendable {
        public var name: String
        public var reason: String
    }

    public struct Result: Equatable, Sendable {
        public var entries: [Entry] = []
        public var skipped: [Skipped] = []
        public var profiles: [ConnectionProfile] { entries.map(\.profile) }
    }

    public static func profiles(fromFile url: URL = defaultFile) -> Result {
        guard let data = try? Data(contentsOf: url) else { return Result() }
        return profiles(connections: data)
    }

    public static func profiles(connections: Data) -> Result {
        guard let root = XMLNode.parse(connections) else { return Result() }
        var result = Result()
        var seen = Set<UUID>()
        for node in root.all("value") where node.attributes["struct-name"] == "db.mgmt.Connection" {
            switch read(node) {
            case .kept(let entry):
                if seen.insert(entry.profile.id).inserted { result.entries.append(entry) }
            case .skipped(let s):
                result.skipped.append(s)
            }
        }
        return result
    }

    // MARK: Pieces

    private enum Outcome {
        case kept(Entry)
        case skipped(Skipped)
    }

    private static func read(_ node: XMLNode) -> Outcome {
        var p: [String: String] = [:]
        for v in node.child(keyed: "parameterValues")?.children ?? [] {
            if let k = v.attributes["key"] { p[k] = v.text }
        }
        let driver = node.child(keyed: "driver")?.text.lowercased() ?? ""
        let host = (p["hostName"] ?? p["host"] ?? "").trimmingCharacters(in: .whitespaces)
        let port = Int(p["port"] ?? "") ?? 3306
        let user = (p["userName"] ?? p["username"] ?? "").trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "root"

        let (group, rawName) = splitName(node.child(keyed: "name")?.text ?? "")
        let shownName = rawName.nilIfEmpty ?? (host.isEmpty ? "(no name)" : "\(user)@\(host)")

        if driver.hasSuffix("native_socket") || p["socket"] != nil && host.isEmpty {
            return .skipped(Skipped(name: shownName, reason: "local socket connections are not supported"))
        }
        if driver.contains("ldap") || driver.contains("kerberos") {
            return .skipped(Skipped(name: shownName, reason: "LDAP and Kerberos sign-in is not supported"))
        }
        if host.isEmpty {
            return .skipped(Skipped(name: shownName, reason: "it has no host"))
        }

        let sshHostText = (p["sshHost"] ?? "").trimmingCharacters(in: .whitespaces)
        var tunnel: SSHTunnelConfig?
        if !sshHostText.isEmpty {
            let (h, sp) = splitHostPort(sshHostText)
            tunnel = SSHTunnelConfig(
                host: h, port: sp,
                user: (p["sshUserName"] ?? "").trimmingCharacters(in: .whitespaces),
                keyPath: (p["sshKeyFile"] ?? "").trimmingCharacters(in: .whitespaces).nilIfEmpty.map(expandHome))
        }

        let identifier = node.child(keyed: "hostIdentifier")?.text.nilIfEmpty
            ?? "Mysql@\(host):\(port)" + (sshHostText.isEmpty ? "" : "@\(sshHostText)")

        let (env, color) = DataGripImport.guessEnvironment(name: shownName, host: host)
        let profile = ConnectionProfile(
            id: profileID(workbenchID: node.attributes["id"], name: shownName, host: host, port: port, user: user),
            name: shownName,
            group: group,
            environment: env,
            color: color,
            host: host,
            port: port,
            user: user,
            database: (p["schema"] ?? "").trimmingCharacters(in: .whitespaces).nilIfEmpty,
            tls: tlsMode(p["useSSL"]),
            ssh: tunnel,
            importedPassword: KeychainItem(service: identifier, account: user))
        return .kept(Entry(profile: profile, passwordService: identifier, passwordAccount: user,
                           filePassword: p["password"]?.nilIfEmpty))
    }

    /// `Group/Name`: the group is the part before the first slash.
    static func splitName(_ raw: String) -> (group: String?, name: String) {
        guard let slash = raw.firstIndex(of: "/") else { return (nil, raw.trimmingCharacters(in: .whitespaces)) }
        let group = raw[..<slash].trimmingCharacters(in: .whitespaces)
        let name = raw[raw.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        return (group.nilIfEmpty, name)
    }

    /// `host` or `host:port`. A bare host, or text whose last part is not a number, is all host.
    static func splitHostPort(_ text: String) -> (host: String, port: Int) {
        if let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]) {
            var host = String(text[..<colon])
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            // Two or more colons and no brackets is a bare IPv6 address, not host:port.
            if host.contains(":") && !text.hasPrefix("[") { return (text, 22) }
            return (host, port)
        }
        return (text, 22)
    }

    /// 0 No, 1 If available (also when missing), 2 Require, 3 and 4 check the certificate.
    static func tlsMode(_ value: String?) -> TLSMode {
        switch Int(value ?? "") {
        case 0: return .disabled
        case 2: return .required
        case 3, 4: return .verifyFull
        default: return .preferred
        }
    }

    /// The Workbench id as a UUID (braces and case do not matter). Anything else gives the same UUID every
    /// time for the same text, so importing twice adds nothing twice.
    static func profileID(workbenchID: String?, name: String, host: String, port: Int, user: String) -> UUID {
        let raw = (workbenchID ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{} \n\t"))
        if let uuid = UUID(uuidString: raw) { return uuid }
        return stableUUID(raw.isEmpty ? "workbench|\(name)|\(host)|\(port)|\(user)" : "workbench-id|\(raw)")
    }

    /// Two FNV-1a runs with different starting values fill 16 bytes. Not secret, only stable.
    static func stableUUID(_ text: String) -> UUID {
        func fnv(_ seed: UInt64) -> UInt64 {
            var h = seed
            for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            return h
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for (i, v) in [fnv(0xcbf29ce484222325), fnv(0x84222325cbf29ce4)].enumerated() {
            for j in 0..<8 { bytes[i * 8 + j] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(j))) }
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// `~/key.pem` becomes a full path. A path without a leading `~` is left as it is.
    static func expandHome(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

private extension XMLNode {
    /// The child whose `key` attribute is this, whatever its element name (`value` or `link`).
    func child(keyed key: String) -> XMLNode? { children.first { $0.attributes["key"] == key } }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
