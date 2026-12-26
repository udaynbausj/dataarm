import Foundation
import Testing
@testable import DataArmCore

private func params(port: Int, tls: TLSMode) -> ConnectParams {
    ConnectParams(host: "127.0.0.1", port: port, user: "me", password: "secret", database: nil, tls: tls,
                  tlsHostname: "localhost", readOnly: false, timeout: .seconds(5), displayAddress: "127.0.0.1:\(port)")
}

@Suite struct TLSTests {
    @Test func anUntrustedCertificateStopsBeforeTheLoginIsSent() async throws {
        let server = try TLSMySQLServer()
        defer { server.stop() }
        await expectDataArmError({ try await ServerConnection.connect(params(port: server.port, tls: .verifyFull)) }) {
            if case .connectionFailed(let m) = $0 { return m.contains("TLS failed") }
            return false
        }
        #expect(server.loginCount == 0)
    }

    @Test(arguments: [TLSMode.required, .verifyFull])
    func aServerWithoutTLSIsRefusedWhenTLSIsRequired(mode: TLSMode) async throws {
        let server = try TLSMySQLServer(offerTLS: false)
        defer { server.stop() }
        await expectDataArmError({ try await ServerConnection.connect(params(port: server.port, tls: mode)) }) {
            if case .connectionFailed(let m) = $0 { return m.contains("does not support TLS") }
            return false
        }
    }
}
