import Foundation
import Testing
@testable import DataArmCore

/// No real SSH server here, so these cover the arguments, the failure path and the watchdog.
@Suite struct SSHTunnelTests {
    @Test func argumentsAreBuiltInOrder() throws {
        let config = SSHTunnelConfig(host: "jump.example.com", port: 2222, user: "deploy", keyPath: "/keys/id_ed25519")
        let args = try SSHTunnel.arguments(config: config, localPort: 50123, remoteHost: "db.internal", remotePort: 3306)
        #expect(args == [
            "-N",
            "-L", "127.0.0.1:50123:db.internal:3306",
            "-p", "2222",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "BatchMode=yes",
            "-o", "ServerAliveInterval=30",
            "-o", "StrictHostKeyChecking=accept-new",
            "-i", "/keys/id_ed25519",
            "deploy@jump.example.com",
        ])
    }

    @Test func argumentsWithoutKeyAndWithTimeout() throws {
        let config = SSHTunnelConfig(host: "10.0.0.5", user: "ec2-user")
        let args = try SSHTunnel.arguments(config: config, localPort: 40000, remoteHost: "fd00::1", remotePort: 3307,
                                           connectTimeoutSeconds: 5)
        #expect(!args.contains("-i"))
        #expect(args.contains("127.0.0.1:40000:[fd00::1]:3307"))
        #expect(args.contains("ConnectTimeout=5"))
        #expect(args.last == "ec2-user@10.0.0.5")
        #expect(args[args.firstIndex(of: "-p")! + 1] == "22")
    }

    @Test func tildeInKeyPathIsExpanded() throws {
        let config = SSHTunnelConfig(host: "h", user: "u", keyPath: "~/.ssh/key.pem")
        let args = try SSHTunnel.arguments(config: config, localPort: 1, remoteHost: "db", remotePort: 3306)
        let key = args[args.firstIndex(of: "-i")! + 1]
        #expect(key == NSHomeDirectory() + "/.ssh/key.pem")
    }

    @Test(arguments: ["-oProxyCommand=touch /tmp/x", "host name", ""])
    func hostsThatLookLikeOptionsAreRejected(host: String) {
        let config = SSHTunnelConfig(host: host, user: "u")
        #expect(throws: DataArmError.self) {
            try SSHTunnel.arguments(config: config, localPort: 1, remoteHost: "db", remotePort: 3306)
        }
    }

    @Test func userThatLooksLikeAnOptionIsRejected() {
        let config = SSHTunnelConfig(host: "h", user: "-v")
        #expect(throws: DataArmError.self) {
            try SSHTunnel.arguments(config: config, localPort: 1, remoteHost: "db", remotePort: 3306)
        }
    }

    @Test func freePortIsFreeAndNotTheRealMySQLPort() throws {
        let port = try SSHTunnel.freeLocalPort()
        #expect(port > 1024 && port != 3306)
        #expect(!SSHTunnel.isListening(port: port))
    }

    @Test func sshThatCannotConnectFailsWithItsOwnMessage() async throws {
        // Port 1 on this machine is closed, so ssh exits at once.
        let port = try SSHTunnel.freeLocalPort()
        let config = SSHTunnelConfig(host: "127.0.0.1", port: 1, user: "nobody")
        let args = try SSHTunnel.arguments(config: config, localPort: port, remoteHost: "127.0.0.1", remotePort: 33306,
                                           connectTimeoutSeconds: 2)
        let tunnel = try SSHTunnel(command: [SSHTunnel.sshPath] + args, localPort: port)
        let start = ContinuousClock.now
        do {
            try await tunnel.waitUntilListening(timeout: .seconds(15))
            Issue.record("Expected the tunnel to fail")
        } catch let DataArmError.tunnelFailed(message) {
            #expect(message.contains("Connection refused") || message.contains("port 1"), "\(message)")
        }
        #expect(ContinuousClock.now - start < .seconds(5))
        tunnel.stop()
    }

    @Test func sessionWithBrokenTunnelFailsWithTunnelError() async {
        var profile = TestDB.profile()
        profile.ssh = SSHTunnelConfig(host: "127.0.0.1", port: 1, user: "nobody")
        let session = Session(profile: profile, password: "x")
        await expectDataArmError({ try await session.open() }) {
            if case .tunnelFailed = $0 { return true }
            return false
        }
        #expect(await !session.isOpen)
    }

    @Test func readyWhenThePortListens() async throws {
        let port = try SSHTunnel.freeLocalPort()
        // Stand-in for ssh: listens on the port and stays up.
        let tunnel = try SSHTunnel(command: ["/usr/bin/nc", "-l", "127.0.0.1", String(port)], localPort: port)
        try await tunnel.waitUntilListening(timeout: .seconds(5))
        #expect(SSHTunnel.isListening(port: port))
        tunnel.stop()
        try await waitUntil { !SSHTunnel.isListening(port: port) }
    }

    @Test func timesOutWhenNothingListens() async throws {
        let port = try SSHTunnel.freeLocalPort()
        let tunnel = try SSHTunnel(command: ["/bin/sleep", "30"], localPort: port)
        do {
            try await tunnel.waitUntilListening(timeout: .milliseconds(300))
            Issue.record("Expected a timeout")
        } catch let DataArmError.tunnelFailed(message) {
            #expect(message.contains("Timed out"))
        }
        try await waitUntil { !tunnel.isRunning }
    }

    @Test func stopKillsTheChild() async throws {
        let marker = "61.\(Int.random(in: 100_000...999_999))"
        let tunnel = try SSHTunnel(command: ["/bin/sleep", marker], localPort: 1)
        try await waitUntil { childAlive(marker) }
        tunnel.stop()
        try await waitUntil { !childAlive(marker) && !tunnel.isRunning }
    }

    /// What the kernel does when the app crashes: our end of the pipe closes. ssh must die.
    @Test func closingTheLifelineKillsTheChild() async throws {
        let marker = "62.\(Int.random(in: 100_000...999_999))"
        let tunnel = try SSHTunnel(command: ["/bin/sleep", marker], localPort: 1)
        try await waitUntil { childAlive(marker) }
        tunnel.closeLifeline()
        try await waitUntil { !childAlive(marker) && !tunnel.isRunning }
    }

    @Test func childThatExitsOnItsOwnEndsTheWatchdog() async throws {
        let tunnel = try SSHTunnel(command: ["/bin/sh", "-c", "echo boom >&2; exit 3"], localPort: 1)
        try await waitUntil { !tunnel.isRunning }
        try await waitUntil { tunnel.errorOutput == "boom" }
    }
}

private func childAlive(_ marker: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", "sleep \(marker)"]
    p.standardOutput = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
    return p.terminationStatus == 0
}

private struct TimedOut: Error {}

private func waitUntil(_ timeout: Duration = .seconds(5), _ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !check() {
        if ContinuousClock.now > deadline { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(50))
    }
}
