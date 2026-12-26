import Foundation
import Testing
@testable import DataArmCore

@Suite(.enabled(if: TestDB.available))
struct ConnectTests {
    @Test func connectsAndReportsVersion() async throws {
        let session = try await TestDB.session()
        #expect(await session.isOpen)
        #expect(await session.serverVersion.hasPrefix("8."))
        await session.close()
        #expect(await !session.isOpen)
    }

    @Test func wrongPasswordIsAnAuthError() async {
        await expectDataArmError({ try await TestDB.session(password: "not-the-password") }) {
            if case .authenticationFailed(let message) = $0 { return message.contains("Access denied") }
            return false
        }
    }

    @Test func noPasswordIsAnAuthError() async {
        await expectDataArmError({ try await TestDB.session(password: nil) }) {
            if case .authenticationFailed = $0 { return true }
            return false
        }
    }

    @Test func closedPortIsAConnectionError() async throws {
        let port = try SSHTunnel.freeLocalPort() // nothing listens there
        #expect(port != 3306)
        let session = Session(profile: TestDB.profile(port: port), password: TestDB.rootPassword)
        let start = ContinuousClock.now
        await expectDataArmError({ try await session.open() }) {
            if case .connectionFailed(let message) = $0 { return message.contains("refused") }
            return false
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func unknownHostIsAConnectionError() async {
        var profile = TestDB.profile()
        profile.host = "no-such-host.invalid"
        let session = Session(profile: profile, password: TestDB.rootPassword)
        await expectDataArmError({ try await session.open() }) {
            if case .connectionFailed = $0 { return true }
            return false
        }
    }

    @Test func unreachableHostTimesOut() async {
        var profile = TestDB.profile()
        profile.host = "10.255.255.1" // not routed anywhere
        let session = Session(profile: profile, password: TestDB.rootPassword,
                              connectTimeout: .seconds(1), keepAliveInterval: .seconds(30))
        let start = ContinuousClock.now
        await expectDataArmError({ try await session.open() }) {
            if case .connectionFailed = $0 { return true }
            return false
        }
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test func unknownDatabaseIsAServerError() async {
        await expectDataArmError({ try await TestDB.session(database: "no_such_db") }) {
            if case .server(1049, _, _) = $0 { return true }
            return false
        }
    }

    @Test func tlsDisabledDoesNotUseTLS() async throws {
        let session = try await TestDB.session(tls: .disabled)
        #expect(await session.controlUsesTLS == false)
        await session.close()
    }

    @Test(arguments: [TLSMode.preferred, .required])
    func tlsPreferredAndRequiredUseTLS(mode: TLSMode) async throws {
        let session = try await TestDB.session(tls: mode)
        #expect(await session.controlUsesTLS == true)
        let tab = try await session.makeQueryConnection()
        let result = try await tab.run("SHOW SESSION STATUS LIKE 'Ssl_cipher'")
        if case .text(let cipher) = result.rows.first?[1] {
            #expect(!cipher.isEmpty)
        } else {
            Issue.record("No cipher reported")
        }
        await session.close()
    }

    @Test func tlsVerifyFullRejectsTheSelfSignedCertificate() async {
        await expectDataArmError({ try await TestDB.session(tls: .verifyFull) }) {
            if case .connectionFailed(let message) = $0 { return message.contains("TLS") }
            return false
        }
    }

    @Test func readOnlyUserCanReadButNotWrite() async throws {
        try await TestDB.withTab(user: "dataarm_ro", password: "dataarm_ro_pw") { _, tab in
            let count = try await tab.run("SELECT COUNT(*) FROM customers")
            #expect(count.rows == [[.text("5000")]])
            await expectDataArmError({ try await tab.run("UPDATE customers SET country = 'IN' WHERE id = 1", askedBy: .person) }) {
                if case .server(1142, _, _) = $0 { return true } // UPDATE command denied
                return false
            }
        }
    }

    @Test func readOnlyProfileRejectsWritesOnTheServer() async throws {
        try await TestDB.withTab(readOnly: true) { session, tab in
            await expectDataArmError({ try await tab.run("UPDATE customers SET country = 'IN' WHERE id = 1", askedBy: .person) }) {
                if case .server(1792, _, _) = $0 { return true } // read-only transaction
                return false
            }
            // Every connection gets the lock, not just the first one.
            let second = try await session.makeQueryConnection()
            await expectDataArmError({ try await second.run("DELETE FROM audit_log", askedBy: .person) }) {
                if case .server(1792, _, _) = $0 { return true }
                return false
            }
            let check = try await second.run("SELECT @@transaction_read_only")
            #expect(check.rows == [[.text("1")]])
        }
    }
}

/// MySQL 8 logs in with caching_sha2_password. The first login after the server's cache is
/// cleared needs the full exchange: the RSA public key without TLS, the plain password with TLS.
@Suite(.enabled(if: TestDB.available), .serialized)
struct CachingSha2Tests {
    private func flushAuthCache() async throws {
        try await TestDB.withTab { _, tab in _ = try await tab.run("FLUSH PRIVILEGES", askedBy: .person) }
    }

    @Test func fullAuthWithoutTLS() async throws {
        try await flushAuthCache()
        let session = try await TestDB.session(user: "dataarm_ro", password: "dataarm_ro_pw", tls: .disabled)
        #expect(await session.controlUsesTLS == false)
        await session.close()
    }

    @Test func fullAuthWithTLS() async throws {
        try await flushAuthCache()
        let session = try await TestDB.session(user: "dataarm_ro", password: "dataarm_ro_pw", tls: .required)
        #expect(await session.controlUsesTLS == true)
        await session.close()
    }

    @Test func wrongPasswordAfterFlushIsAnAuthError() async throws {
        try await flushAuthCache()
        await expectDataArmError({ try await TestDB.session(user: "dataarm_ro", password: "nope", tls: .disabled) }) {
            if case .authenticationFailed = $0 { return true }
            return false
        }
    }
}
