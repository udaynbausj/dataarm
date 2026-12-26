import Foundation
import Testing
@testable import DataArmCore

@Suite struct SecretStoreTests {
    @Test func inMemoryRoundTrip() throws {
        let s = InMemorySecretStore()
        let id = UUID()
        #expect(try s.password(for: id) == nil)
        try s.setPassword("pw1", for: id)
        #expect(try s.password(for: id) == "pw1")
        try s.setPassword("pw2", for: id)
        #expect(try s.password(for: id) == "pw2")
        #expect(try s.password(for: UUID()) == nil)
        try s.deletePassword(for: id)
        #expect(try s.password(for: id) == nil)
        try s.deletePassword(for: id)
    }

    @Test func inMemoryKeepsEmptyAndUnicode() throws {
        let s = InMemorySecretStore()
        let id = UUID()
        try s.setPassword("", for: id)
        #expect(try s.password(for: id) == "")
        try s.setPassword("pä$$wörd 😀'\"\\", for: id)
        #expect(try s.password(for: id) == "pä$$wörd 😀'\"\\")
    }

    @Test func inMemoryIsThreadSafe() async {
        let s = InMemorySecretStore()
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<200 {
                g.addTask { let id = UUID(); try? s.setPassword("\(i)", for: id); _ = try? s.password(for: id); try? s.deletePassword(for: id) }
            }
        }
    }

    /// Uses the real login Keychain with a throwaway service name and removes what it adds.
    /// If the Keychain cannot be used here (locked, sandboxed, CI), the test stops without failing.
    @Test func realKeychainRoundTrip() throws {
        let store = KeychainSecretStore(service: "io.github.udaynbausj.dataarm.test-\(UUID().uuidString)")
        let id = UUID()
        defer { try? store.deletePassword(for: id) }
        do {
            try store.setPassword("first", for: id)
        } catch {
            print("Keychain not available, skipping: \(error)")
            return
        }
        #expect(try store.password(for: id) == "first")
        try store.setPassword("second ü😀", for: id)
        #expect(try store.password(for: id) == "second ü😀")
        #expect(try store.password(for: UUID()) == nil)
        try store.deletePassword(for: id)
        #expect(try store.password(for: id) == nil)
        try store.deletePassword(for: id)   // deleting nothing is fine
    }

    @Test func keychainDefaultServiceName() {
        #expect(KeychainSecretStore().service == "io.github.udaynbausj.dataarm")
    }
}
