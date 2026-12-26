import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// A pretend MySQL server on 127.0.0.1 that offers TLS (unless told not to), accepts any login and answers the driver's start-up query.
final class TLSMySQLServer: @unchecked Sendable {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    private let lock = NSLock()
    private var _logins = 0
    /// How many clients got as far as sending a login.
    var loginCount: Int { lock.withLock { _logins } }
    private var _closed = 0
    private var children: [Channel] = []
    /// How many client sockets have really closed on this side.
    var closedCount: Int { lock.withLock { _closed } }
    var port: Int { channel!.localAddress!.port! }

    /// With `silentAfterLogin` the server stops reading from each client after the start-up query: it never
    /// answers another query and never answers the TLS goodbye, and keeps the socket open.
    init(offerTLS: Bool = true, silentAfterLogin: Bool = false) throws {
        let key = try NIOSSLPrivateKey(bytes: Array(TestCerts.leafKey.utf8), format: .pem)
        let cert = try NIOSSLCertificate.fromPEMBytes(Array(TestCerts.leaf.utf8))
        let ssl = try NIOSSLContext(configuration: .makeServerConfiguration(certificateChain: cert.map { .certificate($0) }, privateKey: .privateKey(key)))
        channel = try ServerBootstrap(group: group)
            .childChannelInitializer { [self] channel in
                self.lock.withLock { self.children.append(channel) }
                return channel.pipeline.addHandler(FakeHandler(ssl: offerTLS ? ssl : nil, silent: silentAfterLogin, onClosed: { [self] in self.lock.withLock { self._closed += 1 } }, onLogin: { [self] in self.lock.withLock { self._logins += 1 } }))
            }
            .bind(host: "127.0.0.1", port: 0).wait()
    }

    /// Starts reading again on every client socket, so the server sees the close the client already did.
    func resumeReading() {
        for c in lock.withLock({ children }) {
            c.eventLoop.execute { c.setOption(.autoRead, value: true).whenSuccess { _ in c.read() } }
        }
    }

    func stop() {
        try? channel?.close().wait()
        try? group.syncShutdownGracefully()
    }

    private final class FakeHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let ssl: NIOSSLContext?
        let onLogin: @Sendable () -> Void
        let silent: Bool
        let onClosed: @Sendable () -> Void
        var pending = ByteBuffer()
        var step = 0 // 0 waiting for SSLRequest or login, 1 waiting for login (after TLS), 2 waiting for query, 3 done

        init(ssl: NIOSSLContext?, silent: Bool, onClosed: @escaping @Sendable () -> Void, onLogin: @escaping @Sendable () -> Void) {
            self.ssl = ssl; self.silent = silent; self.onClosed = onClosed; self.onLogin = onLogin
        }

        func channelInactive(context: ChannelHandlerContext) { onClosed(); context.fireChannelInactive() }

        func channelActive(context: ChannelHandlerContext) {
            // LONG_PASSWORD | CONNECT_WITH_DB | SSL (if offered) | PROTOCOL_41 | TRANSACTIONS | SECURE_CONNECTION | PLUGIN_AUTH | DEPRECATE_EOF
            var caps: UInt32 = 0x1 | 0x8 | 0x200 | 0x2000 | 0x8000 | 0x80000 | 0x0100_0000
            if ssl != nil { caps |= 0x800 }
            var g: [UInt8] = [10] + Array("8.0.40-test".utf8) + [0, 7, 0, 0, 0]
            g += [UInt8](repeating: 0x41, count: 8) + [0]
            g += [UInt8(caps & 0xFF), UInt8((caps >> 8) & 0xFF), 45, 2, 0, UInt8((caps >> 16) & 0xFF), UInt8((caps >> 24) & 0xFF), 21]
            g += [UInt8](repeating: 0, count: 10) + [UInt8](repeating: 0x42, count: 12) + [0]
            g += Array("mysql_native_password".utf8) + [0]
            write(context, seq: 0, g)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buf = unwrapInboundIn(data)
            pending.writeBuffer(&buf)
            while pending.readableBytes >= 4 {
                let n = Int(pending.getInteger(at: pending.readerIndex, as: UInt8.self)!)
                    | Int(pending.getInteger(at: pending.readerIndex + 1, as: UInt8.self)!) << 8
                    | Int(pending.getInteger(at: pending.readerIndex + 2, as: UInt8.self)!) << 16
                guard pending.readableBytes >= 4 + n else { return }
                let seq = pending.getInteger(at: pending.readerIndex + 3, as: UInt8.self)!
                let payload = Array(pending.getBytes(at: pending.readerIndex + 4, length: n)!)
                pending.moveReaderIndex(forwardBy: 4 + n)
                if step == 0, let ssl, n == 32 { // SSLRequest: from here on the client speaks TLS
                    step = 1
                    var rest = pending
                    pending.clear()
                    if let handler = try? NIOSSLServerHandler(context: ssl) {
                        try? context.channel.pipeline.syncOperations.addHandler(handler, position: .first)
                    }
                    if rest.readableBytes > 0 { context.channel.pipeline.fireChannelRead(NIOAny(rest.readSlice(length: rest.readableBytes)!)) }
                    return
                }
                handle(context, seq: seq, payload)
            }
        }

        private func handle(_ context: ChannelHandlerContext, seq: UInt8, _ payload: [UInt8]) {
            switch step {
            case 0, 1:
                onLogin()
                step = 2
                write(context, seq: seq &+ 1, [0, 0, 0, 2, 0, 0, 0])
            case 2: // SELECT CONNECTION_ID(), VERSION(): two text columns, one row
                step = 3
                let replies = [[2], column("id"), column("version"), text("7") + text("8.0.40-test"), [0xFE, 0, 0, 2, 0, 0, 0]]
                for (i, reply) in replies.enumerated() { write(context, seq: seq &+ UInt8(i + 1), reply) }
                if silent { context.channel.setOption(.autoRead, value: false).whenFailure { _ in } }
            default: break
            }
        }

        private func text(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }

        /// A column definition: names, then utf8mb4, length 64, VAR_STRING, no flags, no decimals.
        private func column(_ name: String) -> [UInt8] {
            text("def") + text("") + text("") + text("") + text(name) + text("") + [0x0C, 45, 0, 64, 0, 0, 0, 0xFD, 0, 0, 0, 0, 0]
        }

        private func write(_ context: ChannelHandlerContext, seq: UInt8, _ payload: [UInt8]) {
            let n = payload.count
            var out = context.channel.allocator.buffer(capacity: n + 4)
            out.writeBytes([UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), seq] + payload)
            context.writeAndFlush(NIOAny(out), promise: nil)
        }
    }
}
