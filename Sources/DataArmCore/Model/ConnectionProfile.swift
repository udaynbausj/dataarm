import Foundation

/// A saved connection. The password is NOT stored here; it lives in the Keychain under `id`.
public struct ConnectionProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Folder shown in the connection list. `nil` means top level.
    public var group: String?
    public var environment: ConnectionEnvironment
    public var color: ColorTag
    public var host: String
    public var port: Int
    public var user: String
    /// Database to select after connecting. `nil` means none.
    public var database: String?
    public var tls: TLSMode
    public var ssh: SSHTunnelConfig?
    /// When true the app refuses to send anything that can change data or schema.
    public var readOnly: Bool
    /// Where the program this connection was imported from keeps its password. DataArm reads it once, the first time the connection is opened.
    public var importedPassword: KeychainItem?

    public init(
        id: UUID = UUID(),
        name: String,
        group: String? = nil,
        environment: ConnectionEnvironment = .local,
        color: ColorTag = .gray,
        host: String = "127.0.0.1",
        port: Int = 3306,
        user: String = "root",
        database: String? = nil,
        tls: TLSMode = .preferred,
        ssh: SSHTunnelConfig? = nil,
        readOnly: Bool = false,
        importedPassword: KeychainItem? = nil
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.environment = environment
        self.color = color
        self.host = host
        self.port = port
        self.user = user
        self.database = database
        self.tls = tls
        self.ssh = ssh
        self.readOnly = readOnly
        self.importedPassword = importedPassword
    }
}

/// A password item in the macOS Keychain that belongs to another program.
public struct KeychainItem: Codable, Hashable, Sendable {
    public var service: String
    public var account: String?

    public init(service: String, account: String? = nil) {
        self.service = service
        self.account = account
    }
}

/// Not called `Environment` because that clashes with SwiftUI's `@Environment`.
public enum ConnectionEnvironment: String, Codable, CaseIterable, Sendable {
    case local, development, staging, production
}

/// Colour shown on the connection row and as a strip in its window.
public enum ColorTag: String, Codable, CaseIterable, Sendable {
    case gray, blue, green, yellow, orange, red, purple
}

public enum TLSMode: String, Codable, CaseIterable, Sendable {
    /// Never use TLS.
    case disabled
    /// Use TLS if the server offers it; do not check the certificate.
    case preferred
    /// Fail unless TLS is used; do not check the certificate.
    case required
    /// Fail unless TLS is used and the certificate is valid for the host.
    case verifyFull
}

/// Reach the database through `ssh -L`. We run the system `ssh`, so `~/.ssh/config`,
/// the agent and jump hosts all work as they do in a terminal.
public struct SSHTunnelConfig: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String
    /// Path to a private key file. `nil` means let ssh pick (agent or config).
    public var keyPath: String?

    public init(host: String, port: Int = 22, user: String, keyPath: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.keyPath = keyPath
    }
}
