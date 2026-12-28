import Foundation

enum KeyboardEncodingMode: String, CaseIterable {
    case defaultShortcuts = "default_shortcuts"
    case strictParity = "strict_parity"

    static let storageKey = "keyboardEncodingMode"
    static let defaultValue: KeyboardEncodingMode = .defaultShortcuts

    var displayName: String {
        switch self {
        case .defaultShortcuts:
            return "Mac Shortcuts"
        case .strictParity:
            return "Raw"
        }
    }

    var subtitle: String {
        switch self {
        case .defaultShortcuts:
            return "Ctrl+V pastes, Option+arrow moves a word"
        case .strictParity:
            return "Every key goes to the terminal as typed"
        }
    }
}
