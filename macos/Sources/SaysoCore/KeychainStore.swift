import Foundation
import Security

public final class KeychainSecretStore: @unchecked Sendable {
    private let service: String
    private let keychain: SecKeychain?

    public init(service: String = "ai.sayso.notch") {
        self.service = service
        self.keychain = nil
    }

    /// Reads and writes only the keychain file at `keychainPath`, which the caller has created and unlocked.
    /// For tests, so that they never depend on, or change, the user's keychain list and default.
    /// `SecKeychainOpen` is deprecated, and it is the one way to name a keychain file.
    public init(service: String, keychainPath: String) throws {
        var opened: SecKeychain?
        guard SecKeychainOpen(keychainPath, &opened) == errSecSuccess, let opened else {
            throw SaysoError.unavailable("Keychain")
        }
        self.service = service
        self.keychain = opened
    }

    private func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The query for an existing item, limited to the named keychain when there is one.
    private func search(_ account: String) -> [String: Any] {
        var query = item(account)
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return query
    }

    public func secret(named account: String) -> String? {
        var query = search(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func store(_ value: String, named account: String) throws {
        let data = Data(value.utf8)
        let attributes = [kSecValueData as String: data]
        let update = SecItemUpdate(search(account) as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            var add = item(account)
            if let keychain { add[kSecUseKeychain as String] = keychain }
            add[kSecValueData as String] = data
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
                throw SaysoError.unavailable("Keychain")
            }
        } else if update != errSecSuccess {
            throw SaysoError.unavailable("Keychain")
        }
    }

    public func remove(named account: String) {
        SecItemDelete(search(account) as CFDictionary)
    }
}
