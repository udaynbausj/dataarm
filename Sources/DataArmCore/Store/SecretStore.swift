import Foundation
import Security

/// Where passwords live. Keyed by the connection's `id`.
public protocol SecretStore: Sendable {
    /// `nil` when nothing is stored.
    func password(for id: UUID) throws -> String?
    func setPassword(_ password: String, for id: UUID) throws
    /// Not an error if there is nothing to delete.
    func deletePassword(for id: UUID) throws
}

/// Passwords in the macOS Keychain as generic passwords: service `io.github.udaynbausj.dataarm`, account = profile id.
public struct KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = "io.github.udaynbausj.dataarm") {
        self.service = service
    }

    private func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    /// Passwords already read in this run of the app, so the Keychain is asked once per
    /// connection per launch, not on every connect. Memory only; gone when the app quits.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private func cacheKey(_ id: UUID) -> String { service + "/" + id.uuidString }

    private func cached(_ id: UUID) -> String? {
        Self.cacheLock.lock(); defer { Self.cacheLock.unlock() }
        return Self.cache[cacheKey(id)]
    }

    private func remember(_ password: String?, for id: UUID) {
        Self.cacheLock.lock(); defer { Self.cacheLock.unlock() }
        Self.cache[cacheKey(id)] = password
    }

    public func password(for id: UUID) throws -> String? {
        if let known = cached(id) { return known }
        let fresh = try readFromKeychain(id)
        remember(fresh, for: id)
        return fresh
    }

    private func readFromKeychain(_ id: UUID) throws -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainSecretStore.error(status) }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setPassword(_ password: String, for id: UUID) throws {
        let data = Data(password.utf8)
        defer { remember(password, for: id) }
        let update = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainSecretStore.error(update) }
        var add = query(id)
        add[kSecValueData as String] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainSecretStore.error(status) }
    }

    public func deletePassword(for id: UUID) throws {
        remember(nil, for: id)
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainSecretStore.error(status) }
    }

    static func error(_ status: OSStatus) -> DataArmError {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return .io("Keychain: \(text)")
    }
}

/// Keeps passwords in memory. For tests.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UUID: String] = [:]

    public init() {}

    public func password(for id: UUID) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return items[id]
    }

    public func setPassword(_ password: String, for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        items[id] = password
    }

    public func deletePassword(for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        items[id] = nil
    }
}
