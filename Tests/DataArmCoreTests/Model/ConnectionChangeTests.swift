import Testing
@testable import DataArmCore

private func base() -> ConnectionProfile {
    ConnectionProfile(name: "shop", environment: .local, host: "db", port: 3306, user: "root", database: "shop", readOnly: true)
}

@Suite struct ConnectionChangeTests {
    @Test func nameFolderColourEnvironmentAskNothing() {
        var saved = base()
        saved.name = "renamed"; saved.group = "Folder"; saved.color = .red; saved.environment = .staging
        let c = ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false)
        #expect(!c.needsReconnect)
        #expect(c.prompt(connectionName: "renamed") == nil)
    }

    @Test func importedPasswordAsksNothing() {
        var saved = base()
        saved.importedPassword = KeychainItem(service: "Other Program", account: "me")
        let c = ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false)
        #expect(!c.needsReconnect)
    }

    @Test func eachConnectionSettingAsks() {
        let edits: [(inout ConnectionProfile) -> Void] = [
            { $0.host = "other" }, { $0.port = 3307 }, { $0.user = "bob" }, { $0.database = nil },
            { $0.tls = .required }, { $0.ssh = SSHTunnelConfig(host: "j", user: "u") }, { $0.readOnly = false },
        ]
        for edit in edits {
            var saved = base()
            edit(&saved)
            #expect(ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false).needsReconnect)
        }
    }

    @Test func changedPasswordAsks() {
        #expect(ConnectionChange.evaluate(session: base(), saved: base(), passwordChanged: true).needsReconnect)
    }

    @Test func readOnlyDirectionIsNamed() {
        var rw = base(); rw.readOnly = false
        #expect(ConnectionChange.evaluate(session: rw, saved: base(), passwordChanged: false).readOnly == .turnedOn)
        #expect(ConnectionChange.evaluate(session: base(), saved: rw, passwordChanged: false).readOnly == .turnedOff)
        #expect(ConnectionChange.evaluate(session: base(), saved: base(), passwordChanged: false).readOnly == .same)
    }

    @Test func turningReadOnlyOnSaysWritesAreAlreadyBlocked() {
        var rw = base(); rw.readOnly = false
        let p = ConnectionChange.evaluate(session: rw, saved: base(), passwordChanged: false).prompt(connectionName: "shop")
        #expect(p?.title == "Reconnect shop now?")
        #expect(p?.detail.contains("writes are already blocked") == true)
    }

    @Test func otherChangesUseThePlainWording() {
        var saved = base(); saved.host = "x"
        let p = ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false).prompt(connectionName: "shop")
        #expect(p?.detail == "shop keeps its old settings until you reconnect. Reconnecting closes its tabs.")
    }

    @Test func forcedReadOnlyIsNotADifference() {
        var saved = base(); saved.readOnly = false   // saved says write; this session was opened read-only on purpose
        let c = ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false, keepForcedReadOnly: true)
        #expect(!c.needsReconnect)
        // Turning it off on purpose drops the choice.
        #expect(ConnectionChange.evaluate(session: base(), saved: saved, passwordChanged: false, keepForcedReadOnly: false).readOnly == .turnedOff)
    }

    @Test func blockedWordingNamesTheReconnect() {
        #expect(ReadOnlyWording.blocked(writeAfterReconnect: true).contains("Reconnect"))
        #expect(!ReadOnlyWording.blocked(writeAfterReconnect: false).contains("Reconnect"))
    }
}
