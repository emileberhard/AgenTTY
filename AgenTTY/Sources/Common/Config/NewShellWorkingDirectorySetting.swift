import Foundation

enum NewShellWorkingDirectorySetting {
    static let storageKey = "reuseRightmostShellWorkingDirectoryForNewShells"
    static let defaultValue = true

    static func persistedValue() -> Bool {
        AgenTTYSharedDefaults.store.object(forKey: storageKey) as? Bool ?? defaultValue
    }
}
