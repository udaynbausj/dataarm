import Foundation
import Testing
@testable import DataArmCore

/// Counts how often a fake reader is asked, so a test can say "never".
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var existsItems: [KeychainItem] = [], readItems: [KeychainItem] = []
    var exists: [KeychainItem] { lock.lock(); defer { lock.unlock() }; return existsItems }
    var reads: [KeychainItem] { lock.lock(); defer { lock.unlock() }; return readItems }

    func reader(has: Bool = true, answer: DataGripPasswords.Answer) -> ImportedPasswordReader {
        ImportedPasswordReader(
            exists: { [self] item in lock.lock(); existsItems.append(item); lock.unlock(); return has },
            read: { [self] item in lock.lock(); readItems.append(item); lock.unlock(); return answer })
    }
}

@Suite struct ImportedPasswordsTests {
    static func profile(item: KeychainItem? = nil) -> ConnectionProfile {
        ConnectionProfile(name: "x", host: "h.example.internal", importedPassword: item)
    }

    @Test func oldJSONWithoutTheFieldStillLoads() throws {
        let id = UUID().uuidString
        let json = """
        {"id":"\(id)","name":"old","environment":"local","color":"gray","host":"h","port":3306,"user":"root","tls":"preferred","readOnly":false}
        """
        let p = try JSONDecoder().decode(ConnectionProfile.self, from: Data(json.utf8))
        #expect(p.importedPassword == nil)
        #expect(p.name == "old")
    }

    @Test func theFieldSurvivesJSON() throws {
        let p = Self.profile(item: KeychainItem(service: "Mysql@h:3306", account: "u"))
        let back = try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(p))
        #expect(back.importedPassword == KeychainItem(service: "Mysql@h:3306", account: "u"))
    }

    @Test func itemFallsBackToDataGripsNameFromTheID() {
        let p = Self.profile()
        #expect(ImportedPasswords.item(for: p) == KeychainItem(service: DataGripPasswords.service(for: p.id), account: nil))
        let own = KeychainItem(service: "Mysql@h:3306", account: "u")
        #expect(ImportedPasswords.item(for: Self.profile(item: own)) == own)
    }

    @Test func foundIsSavedAsDataArmsOwn() throws {
        let calls = Calls(), secrets = InMemorySecretStore(), p = Self.profile()
        let r = ImportedPasswords.fetch(for: p, secrets: secrets, reader: calls.reader(answer: .found("pw")))
        #expect(r == .found("pw"))
        #expect(try secrets.password(for: p.id) == "pw")
        #expect(calls.exists.count == 1 && calls.reads.count == 1)
    }

    @Test func noItemMeansNoReadAtAll() throws {
        let calls = Calls(), secrets = InMemorySecretStore(), p = Self.profile()
        let r = ImportedPasswords.fetch(for: p, secrets: secrets, reader: calls.reader(has: false, answer: .found("pw")))
        #expect(r == .none)
        #expect(calls.reads.isEmpty)
        #expect(try secrets.password(for: p.id) == nil)
    }

    @Test func refusedSavesNothing() throws {
        let calls = Calls(), secrets = InMemorySecretStore(), p = Self.profile()
        #expect(ImportedPasswords.fetch(for: p, secrets: secrets, reader: calls.reader(answer: .refused)) == .refused)
        #expect(try secrets.password(for: p.id) == nil)
    }

    @Test func anEmptyPasswordCountsAsNone() throws {
        let secrets = InMemorySecretStore(), p = Self.profile()
        #expect(ImportedPasswords.fetch(for: p, secrets: secrets, reader: Calls().reader(answer: .found(""))) == .none)
        #expect(try secrets.password(for: p.id) == nil)
        #expect(ImportedPasswords.fetch(for: p, secrets: secrets, reader: Calls().reader(answer: .none)) == .none)
    }

    @Test func theRealLookForAnItemThatIsNotThereFindsNothing() {
        // A new random service has no item, so this never shows a macOS question. Never call the real `read` in a test.
        let item = KeychainItem(service: "dataarm-test-" + UUID().uuidString, account: nil)
        #expect(ImportedPasswordReader.keychain.exists(item) == false)
        #expect(ImportedPasswordReader.keychain.exists(KeychainItem(service: item.service, account: "someone")) == false)
    }
}
