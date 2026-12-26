import Foundation

/// One per connection window. Owns the SSH tunnel (if any) and the control connection, which is
/// used for schema reads and for `KILL QUERY`. Each tab gets its own `QueryConnection`.
public actor Session {
    public nonisolated let profile: ConnectionProfile
    private let password: String?

    /// Every statement sent on any connection of this session is reported here. Free when nobody listens.
    public nonisolated let observer = StatementObserver()
    public nonisolated var statementEvents: AsyncStream<StatementEvent> { observer.subscribe() }
    nonisolated let controlSource = UUID()

    public private(set) var serverVersion = ""
    public private(set) var isOpen = false

    /// How long `open()` and reconnects may take.
    var connectTimeout: Duration = .seconds(10)
    /// How often the idle control connection is pinged.
    var keepAliveInterval: Duration = .seconds(30)

    private var tunnel: SSHTunnel?
    private var control: ServerConnection?
    private var reconnecting: Task<ServerConnection, Error>?
    private var controlBusy = 0
    private var keepAlive: Task<Void, Never>?
    private var queryConnections: [ObjectIdentifier: WeakQueryConnection] = [:]

    public init(profile: ConnectionProfile, password: String?) {
        self.profile = profile
        self.password = password
    }

    /// Tests use shorter timings.
    init(profile: ConnectionProfile, password: String?, connectTimeout: Duration, keepAliveInterval: Duration) {
        self.profile = profile
        self.password = password
        self.connectTimeout = connectTimeout
        self.keepAliveInterval = keepAliveInterval
    }

    /// Reads schema on this session's control connection.
    public nonisolated var schema: SchemaReader { SchemaReader(session: self) }

    /// Starts the SSH tunnel if the profile has one, then opens the control connection.
    public func open() async throws {
        guard !isOpen else { return }
        if let ssh = profile.ssh {
            tunnel = try await SSHTunnel.start(config: ssh, remoteHost: profile.host, remotePort: profile.port)
        }
        do {
            let connection = try await ServerConnection.connect(params(database: profile.database))
            control = connection
            serverVersion = connection.serverVersion
            isOpen = true
            startKeepAlive()
        } catch {
            tunnel?.stop()
            tunnel = nil
            throw error
        }
    }

    /// Closes every tab connection, the control connection and the tunnel.
    public func close() async {
        isOpen = false
        keepAlive?.cancel()
        keepAlive = nil
        let tabs = queryConnections.values.compactMap(\.value)
        queryConnections.removeAll()
        reconnecting?.cancel()
        reconnecting = nil
        let control = control
        self.control = nil
        // All at the same time, so ten tabs take about as long as one.
        await withTaskGroup(of: Void.self) { group in
            for tab in tabs { group.addTask { await tab.close() } }
            if let control { group.addTask { await control.close() } }
        }
        tunnel?.stop()
        tunnel = nil
    }

    /// A new server connection for one tab. `database` nil means the profile's default database.
    /// `label` is the short name shown in the Services panel; `kind` says what the connection is for.
    public func makeQueryConnection(database: String? = nil, label: String? = nil,
                                    kind: ConnectionKind = .console) async throws -> QueryConnection {
        try requireOpen()
        let db = database ?? profile.database
        let connection = try await openServerConnection(database: db)
        if !isOpen {
            await connection.drop()
            throw DataArmError.invalid("The connection is not open.")
        }
        let tab = QueryConnection(session: self, connection: connection, database: db,
                                  label: label ?? kind.rawValue, kind: kind)
        queryConnections[ObjectIdentifier(tab)] = WeakQueryConnection(tab)
        queryConnections = queryConnections.filter { $0.value.value != nil }
        return tab
    }

    // MARK: Internal

    func params(database: String?) -> ConnectParams {
        var host = profile.host
        var port = profile.port
        if let tunnel {
            host = "127.0.0.1"
            port = tunnel.localPort
        }
        let display = profile.ssh != nil ? "\(profile.host):\(profile.port) (through SSH)" : "\(profile.host):\(profile.port)"
        return ConnectParams(host: host, port: port, user: profile.user, password: password, database: database,
                             tls: profile.tls, tlsHostname: profile.host, readOnly: profile.readOnly,
                             timeout: connectTimeout, displayAddress: display)
    }

    func openServerConnection(database: String?) async throws -> ServerConnection {
        try requireOpen()
        if let tunnel, !tunnel.isRunning {
            throw DataArmError.tunnelFailed(tunnel.errorOutput.isEmpty ? "The SSH tunnel stopped." : tunnel.errorOutput)
        }
        return try await ServerConnection.connect(params(database: database))
    }

    /// Thread id of the control connection. Tests use it.
    var controlConnectionID: UInt64? { control?.id }
    /// Whether the control connection uses TLS. Tests use it.
    var controlUsesTLS: Bool? { control?.usesTLS }

    /// Runs one statement on the control connection.
    /// Reads only, plus `KILL QUERY <id>`. Anything else is refused before it is sent: the control connection
    /// runs on its own, so it must never be able to change data.
    func runOnControl(_ sql: String) async throws -> QueryCommand {
        try WriteGuard.checkControl(sql)
        let connection = try await controlConnection()
        controlBusy += 1
        defer { controlBusy -= 1 }
        let command = QueryCommand(sql: sql, mode: .collect(limit: nil))
        let start = ContinuousClock.now
        let id = observer.begin(source: controlSource, connectionID: connection.id, label: "schema", kind: .schema,
                                database: profile.database, sql: sql)
        do {
            try await connection.send(command)
        } catch {
            observer.end(id, outcome: StatementObserver.outcome(for: error), duration: ContinuousClock.now - start)
            throw error
        }
        observer.end(id, outcome: command.columns.isEmpty ? .affected(command.summary.affectedRows) : .rows(command.rows.count),
                     duration: ContinuousClock.now - start, executionTime: command.executionTime,
                     fetchTime: command.fetchTime, bytes: command.bytesReceived)
        return command
    }

    /// Stops whatever `connectionID` is running. Errors are ignored: the query may have ended already.
    func killQuery(_ connectionID: UInt64) async {
        _ = try? await runOnControl("KILL QUERY \(connectionID)")
    }

    /// The control connection, reopened once, quietly, if it died while idle.
    private func controlConnection() async throws -> ServerConnection {
        try requireOpen()
        if let control, control.isOpen { return control }
        return try await reconnectControl()
    }

    private func reconnectControl() async throws -> ServerConnection {
        if let reconnecting { return try await reconnecting.value }
        let old = control
        control = nil
        await old?.close()
        let task = Task { try await self.openServerConnection(database: self.profile.database) }
        reconnecting = task
        defer { reconnecting = nil }
        let connection = try await task.value
        if !isOpen {
            // The session was closed while we were reconnecting.
            await connection.drop()
            throw DataArmError.invalid("The connection is not open.")
        }
        control = connection
        return connection
    }

    private func requireOpen() throws {
        guard isOpen else { throw DataArmError.invalid("The connection is not open.") }
    }

    private func startKeepAlive() {
        keepAlive?.cancel()
        let interval = keepAliveInterval
        keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.keepAliveTick()
            }
        }
    }

    /// Pings the control connection when it has been idle; reopens it if it is dead.
    private func keepAliveTick() async {
        guard isOpen, controlBusy == 0, reconnecting == nil else { return }
        if let control, control.isOpen {
            guard ContinuousClock.now - control.lastUsed >= keepAliveInterval else { return }
            if await control.ping(timeout: .seconds(10)) { return }
        }
        _ = try? await reconnectControl()
    }

    func forget(_ tab: QueryConnection) {
        queryConnections[ObjectIdentifier(tab)] = nil
    }
}

private struct WeakQueryConnection {
    weak var value: QueryConnection?
    init(_ value: QueryConnection) { self.value = value }
}
