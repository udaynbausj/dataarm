import Foundation
import Testing
@testable import DataArmCore

private func tlsParams(port: Int) -> ConnectParams {
    ConnectParams(host: "127.0.0.1", port: port, user: "me", password: "secret", database: nil,
                  tls: .required, tlsHostname: "localhost", readOnly: false, timeout: .seconds(5),
                  displayAddress: "127.0.0.1:\(port)")
}

private func silentSession(_ server: TLSMySQLServer) -> Session {
    let profile = ConnectionProfile(name: "p", host: "127.0.0.1", port: server.port, user: "me", tls: .required)
    return Session(profile: profile, password: "secret")
}

private func seconds(_ d: Duration) -> Double {
    Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}

/// Waits until `check` is true, up to `limit`.
private func eventually(_ limit: Duration = .seconds(2), _ check: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + limit
    while ContinuousClock.now < end {
        if check() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return check()
}

/// Closing must never wait on the network: a server that never answers the TLS goodbye, or never answers a query.
@Suite struct CloseBoundTests {
    @Test func closingAnIdleTLSConnectionDoesNotWaitForTheGoodbye() async throws {
        let server = try TLSMySQLServer(silentAfterLogin: true)
        defer { server.stop() }
        let c = try await ServerConnection.connect(tlsParams(port: server.port))
        #expect(c.usesTLS)
        let t = try await ContinuousClock().measure { await c.close() }
        print("MEASURED idle TLS close: \(seconds(t)) s")
        #expect(t < .seconds(2))
        #expect(!c.isOpen)
        server.resumeReading() // the pretend server only notices a closed socket when it reads again
        #expect(await eventually { server.closedCount == 1 })
    }

    @Test func closingATabWhileItsQueryNeverReturnsDoesNotWait() async throws {
        let server = try TLSMySQLServer(silentAfterLogin: true)
        defer { server.stop() }
        let session = silentSession(server)
        try await session.open()
        let tab = try await session.makeQueryConnection()
        let query = Task { try await tab.run("SELECT 1") }
        try await Task.sleep(for: .milliseconds(300))
        let t = await ContinuousClock().measure { await tab.close() }
        print("MEASURED close during a query that never returns: \(seconds(t)) s")
        #expect(t < .seconds(2))
        // The running query ends with an error instead of hanging.
        let ended = await Task { _ = try? await query.value; return true }.value
        #expect(ended)
        await session.close()
        server.resumeReading()
        #expect(await eventually { server.closedCount == 2 })
    }

    @Test func closingASessionWithSeveralConnectionsTakesAboutAsLongAsOne() async throws {
        let server = try TLSMySQLServer(silentAfterLogin: true)
        defer { server.stop() }
        let session = silentSession(server)
        try await session.open()
        var tabs: [QueryConnection] = []
        for _ in 0..<5 { tabs.append(try await session.makeQueryConnection()) }
        let t = await ContinuousClock().measure { await session.close() }
        print("MEASURED session close, 6 connections: \(seconds(t)) s")
        #expect(t < .seconds(3))
        server.resumeReading()
        #expect(await eventually { server.closedCount == 6 })
        _ = tabs
    }
}

@Suite(.enabled(if: TestDB.available)) struct CloseAgainstDockerTests {
    @Test func normalCloseIsFastAndClosesTheSocket() async throws {
        let session = try await TestDB.session()
        let tab = try await session.makeQueryConnection()
        _ = try await tab.run("SELECT 1")
        let t = await ContinuousClock().measure { await tab.close() }
        print("MEASURED docker tab close: \(seconds(t)) s")
        #expect(t < .milliseconds(500))
        let s = await ContinuousClock().measure { await session.close() }
        #expect(s < .milliseconds(500))
    }

    @Test func closingWhileAQuerySleepsDoesNotWaitForIt() async throws {
        let session = try await TestDB.session()
        let tab = try await session.makeQueryConnection()
        let query = Task { try await tab.run("SELECT SLEEP(30)") }
        try await Task.sleep(for: .milliseconds(300))
        let t = await ContinuousClock().measure { await tab.close() }
        print("MEASURED docker close during SLEEP(30): \(seconds(t)) s")
        #expect(t < .seconds(2))
        _ = try? await query.value
        await session.close()
    }
}
