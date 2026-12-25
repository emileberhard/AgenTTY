import Foundation

enum AgenTTYSSHPasswordStoreError: LocalizedError, Equatable {
    case passwordNotFound
    case passwordInvalid
    case keychainStoreFailed(OSStatus)
    case keychainReadFailed(OSStatus)
    case keychainDeleteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .passwordNotFound:
            "No password was found for this host."
        case .passwordInvalid:
            "The stored password is invalid."
        case .keychainStoreFailed:
            "Failed to store the SSH password in Keychain."
        case .keychainReadFailed:
            "Failed to read the SSH password from Keychain."
        case .keychainDeleteFailed:
            "Failed to delete the SSH password from Keychain."
        }
    }
}

nonisolated final class AgenTTYSSHPasswordStore: @unchecked Sendable {
    private let serviceName: String

    @MainActor
    convenience init() {
        self.init(flavor: .current())
    }

    init(flavor: AgenTTYBuildFlavor) {
        serviceName = flavor.sshPasswordBootstrapKeychainServiceV1
    }

    func hasPassword(for credentialID: UUID) -> Bool {
        do {
            _ = try loadPassword(for: credentialID)
            return true
        } catch {
            return false
        }
    }

    func storePassword(_ password: String, credentialID: UUID) throws {
        let normalizedPassword = password.trimmingCharacters(in: .newlines)
        guard !normalizedPassword.isEmpty else {
            throw AgenTTYSSHPasswordStoreError.passwordInvalid
        }

        do {
            try keychainItem(for: credentialID).write(Data(normalizedPassword.utf8))
        } catch {
            throw AgenTTYSSHPasswordStoreError.keychainStoreFailed(error.status)
        }
    }

    func loadPassword(for credentialID: UUID) throws -> String {
        let data: Data?
        do {
            data = try keychainItem(for: credentialID).read()
        } catch {
            throw AgenTTYSSHPasswordStoreError.keychainReadFailed(error.status)
        }
        guard let data else {
            throw AgenTTYSSHPasswordStoreError.passwordNotFound
        }
        guard let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw AgenTTYSSHPasswordStoreError.passwordInvalid
        }
        return password
    }

    func deletePassword(for credentialID: UUID) throws {
        do {
            try keychainItem(for: credentialID).delete()
        } catch {
            throw AgenTTYSSHPasswordStoreError.keychainDeleteFailed(error.status)
        }
    }

    private func keychainItem(for credentialID: UUID) -> AgenTTYKeychainItem {
        AgenTTYKeychainItem(service: serviceName, account: credentialID.uuidString)
    }
}
