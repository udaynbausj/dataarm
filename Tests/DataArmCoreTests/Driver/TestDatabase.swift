import Foundation
import Testing
@testable import DataArmCore

/// The Docker test database. Never anything else: a MySQL on the usual port 3306 may hold real data.
enum TestDB {
    static let host = "127.0.0.1"
    static let port = 33306
    static let rootPassword = "dataarm"

    /// False when `DATAARM_SKIP_DB=1` or nothing answers on the test port. Suites that need the
    /// database use `.enabled(if: TestDB.available)` so they skip cleanly.
    static let available: Bool = {
        precondition(port != 3306, "Tests must never touch the MySQL on port 3306.")
        if ProcessInfo.processInfo.environment["DATAARM_SKIP_DB"] == "1" { return false }
        return canConnect(host: host, port: port, timeoutMS: 1000)
    }()

    static func profile(
        user: String = "root",
        port: Int = TestDB.port,
        database: String? = "dataarm_shop",
        tls: TLSMode = .disabled,
        readOnly: Bool = false
    ) -> ConnectionProfile {
        precondition(port != 3306, "Tests must never touch the MySQL on port 3306.")
        return ConnectionProfile(name: "test", host: host, port: port, user: user, database: database,
                                 tls: tls, readOnly: readOnly)
    }

    /// An open session. Close it with `await session.close()`.
    static func session(
        user: String = "root",
        password: String? = TestDB.rootPassword,
        database: String? = "dataarm_shop",
        tls: TLSMode = .disabled,
        readOnly: Bool = false,
        keepAlive: Duration = .seconds(30)
    ) async throws -> Session {
        let s = Session(profile: profile(user: user, database: database, tls: tls, readOnly: readOnly),
                        password: password, connectTimeout: .seconds(10), keepAliveInterval: keepAlive)
        try await s.open()
        return s
    }

    /// Runs `body` with an open session and one tab, and closes both afterwards.
    static func withTab<T>(
        user: String = "root",
        password: String? = TestDB.rootPassword,
        database: String? = "dataarm_shop",
        readOnly: Bool = false,
        _ body: (Session, QueryConnection) async throws -> T
    ) async throws -> T {
        let session = try await session(user: user, password: password, database: database, readOnly: readOnly)
        do {
            let tab = try await session.makeQueryConnection()
            let result = try await body(session, tab)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    /// Creates a throwaway database, runs `body`, drops it.
    static func withScratchDatabase<T>(_ body: (Session, QueryConnection, String) async throws -> T) async throws -> T {
        let name = "dataarm_scratch_" + UUID().uuidString.prefix(8).lowercased()
        return try await withTab(database: nil) { session, tab in
            _ = try await tab.run("CREATE DATABASE `\(name)`", askedBy: .person)
            do {
                try await tab.use(database: name)
                let result = try await body(session, tab, name)
                _ = try await tab.run("DROP DATABASE `\(name)`", askedBy: .person)
                return result
            } catch {
                _ = try? await tab.run("DROP DATABASE `\(name)`", askedBy: .person)
                throw error
            }
        }
    }

    private static func canConnect(host: String, port: Int, timeoutMS: Int32) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMS) == 1 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }
}

/// Bytes of memory this process uses, as Activity Monitor counts it.
func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

/// Fails the test with a clear message if `body` does not throw `expected`'s case.
func expectDataArmError<T>(
    _ body: () async throws -> T,
    sourceLocation: SourceLocation = #_sourceLocation,
    matches: (DataArmError) -> Bool
) async {
    do {
        _ = try await body()
        Issue.record("Expected an error, got success", sourceLocation: sourceLocation)
    } catch let error as DataArmError {
        #expect(matches(error), "Unexpected error: \(error)", sourceLocation: sourceLocation)
    } catch {
        Issue.record("Expected DataArmError, got \(error)", sourceLocation: sourceLocation)
    }
}

extension Session {
    /// Test setup and clean-up that must change the database. DataArm's own connections cannot, so this plays
    /// the person who asked: it opens a short-lived tab connection and says `.person`.
    @discardableResult
    func runTestWrite(_ sql: String) async throws -> StatementResult {
        let conn = try await makeQueryConnection()
        do {
            let r = try await conn.run(sql, askedBy: .person)
            await conn.close()
            return r
        } catch {
            await conn.close()
            throw error
        }
    }
}
