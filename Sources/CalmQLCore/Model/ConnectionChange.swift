import Foundation

/// What changed between a saved profile and the one an open connection was opened with.
/// Pure, so the question "do we ask to reconnect?" can be tested without a window.
public struct ConnectionChange: Equatable, Sendable {
    public enum ReadOnly: Equatable, Sendable { case same, turnedOn, turnedOff }

    /// Host, port, user, password, database, TLS, SSH or read-only differs: the open connection needs a reconnect.
    public var settingsChanged: Bool
    /// Compared with what the open session really runs with.
    public var readOnly: ReadOnly

    public init(settingsChanged: Bool, readOnly: ReadOnly) { self.settingsChanged = settingsChanged; self.readOnly = readOnly }

    /// `session` is the profile the open session was built from (not the display copy).
    /// `keepForcedReadOnly`: the session was opened with "Open Read-Only"; that choice is not a saved setting,
    /// so it counts as read-only here until the person turns read-only off on purpose.
    public static func evaluate(session: ConnectionProfile, saved: ConnectionProfile, passwordChanged: Bool,
                                keepForcedReadOnly: Bool = false) -> ConnectionChange {
        var wanted = saved
        if keepForcedReadOnly && session.readOnly { wanted.readOnly = true }
        let readOnly: ReadOnly = session.readOnly == wanted.readOnly ? .same : (wanted.readOnly ? .turnedOn : .turnedOff)
        let changed = passwordChanged
            || session.host != wanted.host || session.port != wanted.port || session.user != wanted.user
            || session.database != wanted.database || session.tls != wanted.tls || session.ssh != wanted.ssh
            || readOnly != .same
        return ConnectionChange(settingsChanged: changed, readOnly: readOnly)
    }

    public var needsReconnect: Bool { settingsChanged }

    /// The question for the sheet, or nil when nothing needs a reconnect.
    public func prompt(connectionName name: String) -> ReconnectPrompt? {
        guard needsReconnect else { return nil }
        if readOnly == .turnedOn {
            return ReconnectPrompt(title: "Reconnect \(name) now?",
                                   detail: "\(name) is read-only now, and writes are already blocked. Reconnect to lock it on the server too. Reconnecting closes its tabs.")
        }
        return ReconnectPrompt(title: "Reconnect \(name) now?",
                               detail: "\(name) keeps its old settings until you reconnect. Reconnecting closes its tabs.")
    }
}

public struct ReconnectPrompt: Equatable, Sendable {
    public var title: String
    public var detail: String
    public static let reconnectButton = "Reconnect"
    public static let laterButton = "Later"
    public init(title: String, detail: String) { self.title = title; self.detail = detail }
}

/// Words shown when a write is refused on a read-only connection.
public enum ReadOnlyWording {
    public static let reconnectForWrite = "This connection was opened read-only. Reconnect to use write access."
    public static let blockedStatement = "Read-only connection: this statement can change data, so nothing was sent."

    /// `writeAfterReconnect`: the saved settings allow writes but the open connection is still read-only.
    public static func blocked(writeAfterReconnect: Bool) -> String {
        writeAfterReconnect ? reconnectForWrite : blockedStatement
    }
}
