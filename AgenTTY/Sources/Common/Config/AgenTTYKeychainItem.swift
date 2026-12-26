import Foundation
@unsafe @preconcurrency import Security

nonisolated struct AgenTTYKeychainError: Error {
    let status: OSStatus
}

nonisolated struct AgenTTYKeychainItem: Sendable {
    let service: String
    let account: String

    func read() throws(AgenTTYKeychainError) -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return result as? Data ?? Data()
        case errSecItemNotFound:
            return nil
        default:
            throw AgenTTYKeychainError(status: status)
        }
    }

    func write(_ data: Data) throws(AgenTTYKeychainError) {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(identity.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw AgenTTYKeychainError(status: status)
        }
    }

    func delete() throws(AgenTTYKeychainError) {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AgenTTYKeychainError(status: status)
        }
    }

    private var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
