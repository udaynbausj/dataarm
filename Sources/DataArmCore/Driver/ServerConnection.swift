import Foundation
import Logging
import MySQLNIO
import NIOSSL

/// Everything needed to open one server connection.
struct ConnectParams: Sendable {
    var host: String
    var port: Int
    var user: String
    var password: String?
    var database: String?
    var tls: TLSMode
    /// Name the TLS certificate must match. Differs from `host` when going through an SSH tunnel.
    var tlsHostname: String
    var readOnly: Bool
    var timeout: Duration

    /// For messages: where the user thinks they are connecting.
    var displayAddress: String
}

/// One open MySQL connection, wrapping MySQLNIO. Nothing outside `Driver/` sees MySQLNIO types.
final class ServerConnection: @unchecked Sendable {
    let mysql: MySQLConnection
    /// The server's thread id for this connection, used for `KILL QUERY`.
    let id: UInt64
    let serverVersion: String
    let usesTLS: Bool

    private let lock = NSLock()
    private var _lastUsed = ContinuousClock.now

    var isOpen: Bool { !mysql.isClosed }
    var eventLoop: any EventLoop { mysql.eventLoop }
    var channel: any Channel { mysql.channel }
    var lastUsed: ContinuousClock.Instant { lock.withLock { _lastUsed } }

    private init(mysql: MySQLConnection, id: UInt64, serverVersion: String, usesTLS: Bool) {
        self.mysql = mysql
        self.id = id
        self.serverVersion = serverVersion
        self.usesTLS = usesTLS
    }

    deinit {
        // MySQLNIO asserts if a connection is released while still open. Keep it alive until closed.
        let m = mysql
        if !m.isClosed { m.close().whenComplete { _ in _ = m } }
    }

    static var quietLogger: Logger {
        var logger = Logger(label: "dataarm.mysql")
        logger.logLevel = .critical
        return logger
    }

    // MARK: Connect

    static func connect(_ p: ConnectParams) async throws -> ServerConnection {
        let deadline = ContinuousClock.now + p.timeout
        let addresses = try await resolve(host: p.host, port: p.port, display: p.displayAddress)
        var tlsConfig: TLSConfiguration?
        switch p.tls {
        case .disabled:
            tlsConfig = nil
        case .preferred, .required:
            var c = TLSConfiguration.makeClientConfiguration()
            c.certificateVerification = .none
            tlsConfig = c
        case .verifyFull:
            var c = TLSConfiguration.makeClientConfiguration()
            c.certificateVerification = .fullVerification
            tlsConfig = c
        }
        // The default wait for the server's TLS goodbye is 5 seconds.
        tlsConfig?.shutdownTimeout = politeCloseLimit.timeAmount
        // NIOSSL refuses an IP address as the SNI name; without one it checks the peer's IP instead.
        let sniName = isIPAddress(p.tlsHostname) ? nil : p.tlsHostname

        var lastError: Error = DataArmError.connectionFailed("Could not connect to \(p.displayAddress).")
        var mysql: MySQLConnection?
        for address in addresses {
            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero { break }
            do {
                mysql = try await connectOnce(to: address, p, tls: tlsConfig, sniName: sniName, timeout: remaining)
                break
            } catch {
                lastError = error
                // Try the next address only when this one could not be reached at all.
                if !isUnreachable(error) { break }
            }
        }
        guard let mysql else { throw mapConnectError(lastError, p) }

        let usesTLS = (try? await mysql.channel.pipeline.handler(type: NIOSSLClientHandler.self)
            .map { _ in true }.get()) ?? false
        if !usesTLS && (p.tls == .required || p.tls == .verifyFull) {
            try? await mysql.close().get()
            throw DataArmError.connectionFailed("\(p.displayAddress) does not support TLS, and this connection requires it.")
        }

        do {
            let probe = QueryCommand(sql: "SELECT CONNECTION_ID(), VERSION()", mode: .collect(limit: nil))
            try await send(probe, on: mysql)
            guard let row = probe.rows.first, row.count == 2,
                  case .text(let idText) = row[0], let id = UInt64(idText),
                  case .text(let version) = row[1]
            else { throw DataArmError.connectionFailed("The server did not report its connection id.") }
            let connection = ServerConnection(mysql: mysql, id: id, serverVersion: version, usesTLS: usesTLS)
            if p.readOnly {
                // Server-side lock: this session's transactions cannot write.
                try await connection.execute("SET SESSION TRANSACTION READ ONLY")
            }
            return connection
        } catch {
            try? await mysql.close().get()
            throw error
        }
    }

    private struct Timeout: Error {}

    /// MySQLNIO's connect has no timeout of its own for the handshake, so we add one.
    private static func connectOnce(to address: SocketAddress, _ p: ConnectParams, tls: TLSConfiguration?,
                                    sniName: String?, timeout: Duration) async throws -> MySQLConnection {
        let loop = MultiThreadedEventLoopGroup.singleton.any()
        let promise = loop.makePromise(of: MySQLConnection.self)
        final class Once: @unchecked Sendable { var done = false } // event loop only
        let once = Once()
        let timer = loop.scheduleTask(in: timeout.timeAmount) {
            if !once.done { once.done = true; promise.fail(Timeout()) }
        }
        MySQLConnection.connect(
            to: address,
            username: p.user,
            database: p.database ?? "",
            password: p.password,
            tlsConfiguration: tls,
            serverHostname: sniName,
            logger: quietLogger,
            on: loop
        ).hop(to: loop).whenComplete { result in
            timer.cancel()
            switch result {
            case .success(let conn):
                if once.done {
                    // We already gave up on this one.
                    conn.close().whenComplete { _ in _ = conn }
                } else {
                    once.done = true
                    promise.succeed(conn)
                }
            case .failure(let error):
                if !once.done { once.done = true; promise.fail(error) }
            }
        }
        return try await promise.futureResult.get()
    }

    // MARK: Commands

    /// Sends a command and maps every failure to `DataArmError`.
    func send(_ command: any MySQLCommand) async throws {
        lock.withLock { _lastUsed = .now }
        defer { lock.withLock { _lastUsed = .now } }
        try await Self.send(command, on: mysql)
    }

    static func send(_ command: any MySQLCommand, on mysql: MySQLConnection) async throws {
        do {
            try await mysql.send(command, logger: quietLogger).get()
        } catch {
            throw mapRunError(error)
        }
    }

    /// Runs a statement and returns its rows (all of them).
    @discardableResult
    func execute(_ sql: String) async throws -> [Row] {
        let command = QueryCommand(sql: sql, mode: .collect(limit: nil))
        try await send(command)
        return command.rows
    }

    /// True when the server answered a ping within `timeout`.
    func ping(timeout: Duration) async -> Bool {
        guard isOpen else { return false }
        let loop = eventLoop
        let promise = loop.makePromise(of: Void.self)
        final class Once: @unchecked Sendable { var done = false }
        let once = Once()
        let timer = loop.scheduleTask(in: timeout.timeAmount) {
            if !once.done { once.done = true; promise.fail(Timeout()) }
        }
        lock.withLock { _lastUsed = .now }
        mysql.send(PingCommand(), logger: Self.quietLogger).hop(to: loop).whenComplete { result in
            timer.cancel()
            guard !once.done else { return }
            once.done = true
            promise.completeWith(result)
        }
        do {
            try await promise.futureResult.get()
            return true
        } catch {
            return false
        }
    }

    /// How long the polite close may take. After that the socket is dropped.
    static let politeCloseLimit: Duration = .seconds(1)

    /// Closes the connection. Always done within about `politeCloseLimit`, whatever the server does.
    func close() async {
        guard isOpen else { return }
        let ch = channel
        let loop = ch.eventLoop
        // A server that never answers TLS goodbye would otherwise keep us waiting.
        loop.execute {
            ch.close(mode: .all, promise: nil)
            let timer = loop.scheduleTask(in: Self.politeCloseLimit.timeAmount) { Self.dropNow(ch) }
            ch.closeFuture.whenComplete { _ in timer.cancel() }
        }
        try? await ch.closeFuture.get()
    }

    /// Drops the socket at once, with no goodbye. For a connection whose query is still running.
    func drop() async {
        guard isOpen else { return }
        let ch = channel
        ch.eventLoop.execute { Self.dropNow(ch) }
        try? await ch.closeFuture.get()
    }

    /// Must run on the channel's event loop. Starts the close below the TLS handler, which would wait for the
    /// other side's goodbye.
    private static func dropNow(_ ch: any Channel) {
        if let tls = try? ch.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self) {
            tls.close(mode: .all, promise: nil)
        } else {
            ch.close(mode: .all, promise: nil)
        }
    }

    // MARK: Errors

    static func mapRunError(_ error: Error) -> DataArmError {
        if let e = error as? DataArmError { return e }
        if let e = error as? MySQLError {
            switch e {
            case .server(let packet):
                return .server(code: Int(packet.errorCode.rawValue), sqlState: packet.sqlState ?? "",
                               message: packet.errorMessage)
            case .closed:
                return .connectionLost("The connection to the server was lost.")
            default:
                return .connectionLost("The connection to the server was lost: \(e.message)")
            }
        }
        return .connectionLost("The connection to the server was lost: \(describe(error))")
    }

    static func mapConnectError(_ error: Error, _ p: ConnectParams) -> DataArmError {
        if error is Timeout {
            return .connectionFailed("Timed out connecting to \(p.displayAddress).")
        }
        if let e = error as? DataArmError { return e }
        if let e = error as? MySQLError {
            switch e {
            case .server(let packet):
                let code = Int(packet.errorCode.rawValue)
                // 1045 wrong user or password, 1698 no password allowed, 1862 password expired.
                if [1045, 1698, 1862].contains(code) {
                    return .authenticationFailed(packet.errorMessage)
                }
                if code == 1049 || code == 1044 {
                    return .server(code: code, sqlState: packet.sqlState ?? "", message: packet.errorMessage)
                }
                return .connectionFailed(packet.errorMessage)
            case .unsupportedAuthPlugin, .authPluginDataError, .missingAuthPluginInlineData,
                 .missingOrInvalidAuthMoreDataStatusTag, .missingOrInvalidAuthPluginInlineCommand,
                 .secureConnectionRequired:
                return .authenticationFailed(e.message)
            case .closed:
                return .connectionFailed("\(p.displayAddress) closed the connection during login.")
            default:
                return .connectionFailed("Could not connect to \(p.displayAddress): \(e.message)")
            }
        }
        if error is NIOSSLError || error is NIOSSLExtraError || error is BoringSSLError {
            return .connectionFailed("TLS failed with \(p.displayAddress): \(describe(error))")
        }
        return .connectionFailed("Could not connect to \(p.displayAddress): \(describe(error))")
    }

    private static func isUnreachable(_ error: Error) -> Bool {
        if error is NIOConnectionError || error is IOError { return true }
        if let e = error as? ChannelError, case .connectTimeout = e { return true }
        return false
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? IOError { return String(cString: strerror(e.errnoCode)) }
        if let e = error as? NIOConnectionError {
            if let first = e.connectionErrors.first { return describe(first.error) }
            return "could not connect"
        }
        if let e = error as? ChannelError, case .connectTimeout = e { return "timed out" }
        if let e = error as? NIOSSLError {
            switch e {
            case .handshakeFailed(let inner): return "handshake failed (\(inner))"
            default: return "\(e)"
            }
        }
        return "\(error)"
    }

    // MARK: Addresses

    static func isIPAddress(_ s: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, s, &v4) == 1 || inet_pton(AF_INET6, s, &v6) == 1
    }

    /// All addresses for `host`, resolved off the cooperative pool because getaddrinfo blocks.
    static func resolve(host: String, port: Int, display: String) async throws -> [SocketAddress] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var list: UnsafeMutablePointer<addrinfo>?
                let rc = getaddrinfo(host, String(port), &hints, &list)
                guard rc == 0, let list else {
                    let why = String(cString: gai_strerror(rc))
                    continuation.resume(throwing: DataArmError.connectionFailed("Could not find \(display): \(why)"))
                    return
                }
                defer { freeaddrinfo(list) }
                var out: [SocketAddress] = []
                var node: UnsafeMutablePointer<addrinfo>? = list
                while let n = node {
                    if let sa = n.pointee.ai_addr {
                        switch n.pointee.ai_family {
                        case AF_INET:
                            let v4 = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                            out.append(SocketAddress(v4, host: host))
                        case AF_INET6:
                            let v6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                            out.append(SocketAddress(v6, host: host))
                        default:
                            break
                        }
                    }
                    node = n.pointee.ai_next
                }
                if out.isEmpty {
                    continuation.resume(throwing: DataArmError.connectionFailed("Could not find \(display)."))
                } else {
                    continuation.resume(returning: out)
                }
            }
        }
    }
}

extension Duration {
    var timeAmount: TimeAmount {
        .nanoseconds(components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000)
    }
}
