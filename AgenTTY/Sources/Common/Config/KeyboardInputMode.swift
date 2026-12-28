import Foundation

enum KeyboardInputMode: String, CaseIterable {
    case custom = "custom"
    case system = "system"

    static let storageKey = "keyboardInputMode"
    static let defaultValue: KeyboardInputMode = .custom

    var displayName: String {
        switch self {
        case .custom:
            return "AgenTTY"
        case .system:
            return "System"
        }
    }
}
