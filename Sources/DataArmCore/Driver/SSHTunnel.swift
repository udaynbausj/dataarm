import Foundation

/// Runs `/usr/bin/ssh -N -L` as a child process so the database is reachable on a local port.
///
/// We use the system ssh so `~/.ssh/config`, the agent and jump hosts work as in a terminal.
///
/// ssh must never outlive the app, even if the app crashes. So ssh is started by a tiny shell
/// script that also holds the read end of a pipe whose write end only we hold. When we stop the
/// tunnel, or when our process dies for any reason, the kernel closes that pipe, the script's
/// `read` returns, and it kills ssh.
final class SSHTunnel: @unchecked Sendable {
    static let sshPath = "/usr/bin/ssh"

    /// The shell script described above. `$@` is the command to run (ssh and its arguments).
    static let watchdogScript = """
    exec 3<&0 0</dev/null
    "$@" 3<&- &
    child=$!
    { read -r _ <&3; kill -TERM "$child" 2>/dev/null; } &
    watcher=$!
    wait "$child"; status=$?
    kill "$watcher" 2>/dev/null
    exit "$status"
    """

    let localPort: Int
    private let process = Process()
    private let lifeline = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var stderrData = Data()
    private var stopped = false

    /// The arguments for ssh. Rejects values that ssh would read as options.
    static func arguments(config: SSHTunnelConfig, localPort: Int, remoteHost: String, remotePort: Int,
                          connectTimeoutSeconds: Int? = nil) throws -> [String] {
        for (label, value) in [("SSH host", config.host), ("SSH user", config.user), ("database host", remoteHost)] {
            if value.isEmpty { throw DataArmError.invalid("The \(label) is empty.") }
            if value.hasPrefix("-") || value.contains(where: { $0.isWhitespace || $0.isNewline }) {
                throw DataArmError.invalid("The \(label) \"\(value)\" is not valid.")
            }
        }
        // An IPv6 address must be in brackets inside -L.
        let target = remoteHost.contains(":") ? "[\(remoteHost)]" : remoteHost
        var args = [
            "-N",
            "-L", "127.0.0.1:\(localPort):\(target):\(remotePort)",
            "-p", String(config.port),
            "-o", "ExitOnForwardFailure=yes",
            "-o", "BatchMode=yes",
            "-o", "ServerAliveInterval=30",
            "-o", "StrictHostKeyChecking=accept-new",
        ]
        if let seconds = connectTimeoutSeconds {
            args += ["-o", "ConnectTimeout=\(seconds)"]
        }
        if let key = config.keyPath, !key.isEmpty {
            args += ["-i", (key as NSString).expandingTildeInPath]
        }
        args += ["\(config.user)@\(config.host)"]
        return args
    }

    /// Starts ssh and waits until the local port is listening.
    static func start(config: SSHTunnelConfig, remoteHost: String, remotePort: Int,
                      timeout: Duration = .seconds(15)) async throws -> SSHTunnel {
        let port = try freeLocalPort()
        let args = try arguments(config: config, localPort: port, remoteHost: remoteHost, remotePort: remotePort,
                                 connectTimeoutSeconds: 10)
        let tunnel = try SSHTunnel(command: [sshPath] + args, localPort: port)
        try await tunnel.waitUntilListening(timeout: timeout)
        return tunnel
    }

    /// Launches `command` under the watchdog. Tests pass other commands than ssh.
    init(command: [String], localPort: Int) throws {
        self.localPort = localPort
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.watchdogScript, "dataarm-ssh"] + command
        process.standardInput = lifeline
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self, !chunk.isEmpty else { return }
            self.lock.withLock {
                if self.stderrData.count < 64 * 1024 { self.stderrData.append(chunk) }
            }
        }
        do {
            try process.run()
        } catch {
            throw DataArmError.tunnelFailed("Could not start ssh: \(error.localizedDescription)")
        }
    }

    deinit {
        stop()
    }

    var isRunning: Bool { process.isRunning }
    var processID: Int32 { process.processIdentifier }

    /// What ssh printed on stderr so far.
    var errorOutput: String {
        lock.withLock { String(decoding: stderrData, as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func waitUntilListening(timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if !process.isRunning {
                throw DataArmError.tunnelFailed(await exitMessage())
            }
            if Self.isListening(port: localPort) {
                // ssh exits right after binding if the forward fails; give it a moment to do so.
                try? await Task.sleep(for: .milliseconds(100))
                if process.isRunning { return }
                throw DataArmError.tunnelFailed(await exitMessage())
            }
            if ContinuousClock.now >= deadline {
                stop()
                let detail = errorOutput.isEmpty ? "" : "\n\(errorOutput)"
                throw DataArmError.tunnelFailed("Timed out waiting for the SSH tunnel.\(detail)")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func exitMessage() async -> String {
        // Let the last of stderr arrive.
        try? await Task.sleep(for: .milliseconds(100))
        let output = errorOutput
        if !output.isEmpty { return output }
        return "ssh exited with status \(process.terminationStatus)."
    }

    /// Closes our end of the pipe; the watchdog then kills ssh. Same thing the kernel does if we crash.
    func closeLifeline() {
        try? lifeline.fileHandleForWriting.close()
    }

    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        closeLifeline()
        if process.isRunning {
            // The watchdog should exit almost at once; make sure of it.
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }

    // MARK: Ports

    /// A port nobody is using right now, picked by the kernel.
    static func freeLocalPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DataArmError.tunnelFailed("Could not pick a local port.") }
        defer { close(fd) }
        var addr = loopback(port: 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw DataArmError.tunnelFailed("Could not pick a local port.") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { throw DataArmError.tunnelFailed("Could not pick a local port.") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    /// True when something is listening on 127.0.0.1:`port`.
    ///
    /// We test by trying to bind the port rather than connecting to it: a test connection would be
    /// forwarded to the database, which counts a connection that never logs in as a failed login
    /// and blocks the host after `max_connect_errors` of them.
    static func isListening(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = loopback(port: port)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return rc != 0 && errno == EADDRINUSE
    }

    private static func loopback(port: Int) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }
}
