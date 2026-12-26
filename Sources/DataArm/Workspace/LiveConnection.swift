import AppKit
import DataArmCore

extension Notification.Name {
    /// A connection's phase changed (connecting, connected, failed, lost, disconnected). `object` is its id (`UUID`).
    /// A live connection's read-only switch changed. `object` is its `WorkspaceContext`.
    static let dataArmConnectionReadOnlyDidChange = Notification.Name("dataarm.connectionReadOnlyDidChange")
    static let dataArmConnectionPhaseDidChange = Notification.Name("dataarm.connectionPhaseDidChange")
}

/// Where one saved connection is, as the tree and the chrome show it.
enum ConnectionPhase: Equatable {
    case disconnected
    case connecting
    case connected
    /// Reconnecting after the session was lost.
    case reconnecting
    case lost(String)
    case failed(String)

    var isUsable: Bool { self == .connected }
}

/// One connected profile: its session, its schema model and the context its tabs get.
/// Several are live at once in the main window.
@MainActor
final class LiveConnection {
    /// The profile as shown. Name, colour and environment follow the saved one at once. Read-only can only
    /// turn ON at once; turning it off, and every other connection setting, waits for a reconnect (`session.profile`).
    var profile: ConnectionProfile
    let session: Session
    /// Opened with "Open Read-Only" on a connection saved as writable. A plain reconnect keeps that choice.
    var forcedReadOnly = false
    /// The saved password changed after this session opened; only a new session uses it.
    var passwordChangedSinceOpen = false
    let schema: SchemaModel
    let context: WorkspaceContext
    let serverVersion: String
    var health: Task<Void, Never>?

    var id: UUID { profile.id }

    init(profile: ConnectionProfile, session: Session, serverVersion: String) {
        self.profile = profile
        self.session = session
        self.serverVersion = serverVersion
        schema = SchemaModel(session: session, initialDatabase: profile.database)
        context = WorkspaceContext(session: session, profile: profile, currentDatabase: profile.database)
    }

    /// Saved settings against the open connection. The session decides the server-side lock; the shown profile is
    /// the client-side lock, which can be ON while the session is not. Either one differing means a reconnect.
    func change(saved: ConnectionProfile, passwordChanged: Bool) -> ConnectionChange {
        let c = ConnectionChange.evaluate(session: session.profile, saved: saved,
                                          passwordChanged: passwordChanged || passwordChangedSinceOpen, keepForcedReadOnly: forcedReadOnly)
        let wantsReadOnly = saved.readOnly || (forcedReadOnly && session.profile.readOnly)
        if !c.needsReconnect, profile.readOnly != wantsReadOnly { return ConnectionChange(settingsChanged: true, readOnly: .turnedOff) }
        return c
    }

    /// Reads the password and opens a session. Throws what `Session.open()` throws; nothing stays open then.
    /// `imported` looks at the program the connection came from, when DataArm has no password of its own yet.
    static func open(_ profile: ConnectionProfile, secrets: SecretStore, imported: ImportedPasswordReader? = nil,
                     password override: String? = nil) async throws -> LiveConnection {
        let id = profile.id
        let password: String?
        if let override {
            password = override
        } else {
            password = try await Task.detached(priority: .userInitiated) { () throws -> String? in
                let own = try secrets.password(for: id)
                guard own?.isEmpty ?? true, let imported else { return own }
                switch ImportedPasswords.fetch(for: profile, secrets: secrets, reader: imported) {
                case .found(let pw): return pw
                case .none: return own
                case .refused: throw DataArmError.invalid(refusedMessage)
                }
            }.value
        }
        let session = Session(profile: profile, password: password)
        try await session.open()
        return LiveConnection(profile: profile, session: session, serverVersion: await session.serverVersion)
    }

    static let refusedMessage = "macOS was not allowed to read this connection's saved password. Open the connection again and choose Allow, or type the password in Edit."

    /// `mysql://user@host:port/database` without the password, for "Copy URL".
    static func url(for p: ConnectionProfile) -> String {
        var s = "mysql://\(p.user)@\(p.host):\(p.port)"
        if let db = p.database, !db.isEmpty { s += "/\(db)" }
        return s
    }
}

/// The write-access question for production, the same as the welcome window asks.
@MainActor
enum ProductionWriteConfirm {
    enum Answer { case readOnly, write, cancel }

    static func ask(for profile: ConnectionProfile, on window: NSWindow, done: @escaping (Answer) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Connect to production with write access?"
        alert.informativeText = "\(profile.name) can change production data. Open it read-only instead if you only need to look."
        let readOnly = alert.addButton(withTitle: "Open Read-Only")
        readOnly.keyEquivalent = "\r"
        alert.addButton(withTitle: "Connect with Write Access")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn: done(.readOnly)
            case .alertSecondButtonReturn: done(.write)
            default: done(.cancel)
            }
        }
    }
}
