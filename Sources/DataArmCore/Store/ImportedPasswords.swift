import Foundation
import Security

/// How DataArm looks at another program's saved password. Tests pass fakes, so the real Keychain is never asked.
public struct ImportedPasswordReader: Sendable {
    /// Never shows a macOS question: it only looks whether the item is there.
    public var exists: @Sendable (KeychainItem) -> Bool
    /// May show one macOS question.
    public var read: @Sendable (KeychainItem) -> DataGripPasswords.Answer

    public init(exists: @escaping @Sendable (KeychainItem) -> Bool,
                read: @escaping @Sendable (KeychainItem) -> DataGripPasswords.Answer) {
        self.exists = exists
        self.read = read
    }

    private static func query(_ item: KeychainItem) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: item.service,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account = item.account { q[kSecAttrAccount as String] = account }
        return q
    }

    /// The real Keychain.
    public static let keychain = ImportedPasswordReader(
        exists: { item in
            // Attributes only: macOS never asks for this.
            var q = query(item)
            q[kSecReturnAttributes as String] = true
            var result: CFTypeRef?
            return SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess
        },
        read: { item in
            var q = query(item)
            q[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            if status == errSecItemNotFound { return .none }
            guard status == errSecSuccess else { return .refused }
            guard let data = result as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return .none }
            return .found(text)
        })
}

public enum ImportedPasswords {
    /// `profile.importedPassword`, or DataGrip's item for this id (connections imported by older builds have no field; DataGrip's item is named by the id).
    public static func item(for profile: ConnectionProfile) -> KeychainItem {
        profile.importedPassword ?? KeychainItem(service: DataGripPasswords.service(for: profile.id), account: nil)
    }

    public enum Fetch: Equatable, Sendable { case found(String), none, refused }

    /// Call only when DataArm has no password for `profile`. Looks silently; if an item is there reads it (one question) and saves it into `secrets`.
    public static func fetch(for profile: ConnectionProfile, secrets: SecretStore, reader: ImportedPasswordReader) -> Fetch {
        let item = item(for: profile)
        guard reader.exists(item) else { return .none }
        switch reader.read(item) {
        case .none: return .none
        case .refused: return .refused
        case .found(let password):
            guard !password.isEmpty else { return .none }
            try? secrets.setPassword(password, for: profile.id)
            return .found(password)
        }
    }
}
