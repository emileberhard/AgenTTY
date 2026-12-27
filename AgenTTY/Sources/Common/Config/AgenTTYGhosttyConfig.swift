import Foundation

enum AgenTTYGhosttyConfig {
    enum CursorStyle: String {
        case block
        case bar
        case underline
        case blockHollow = "block_hollow"
    }

    enum WindowPaddingBalance: String {
        case disabled = "false"
        case balanced = "true"
    }

    enum WindowPaddingColor: String {
        case background
        case extend
        case extendAlways = "extend-always"
    }

    struct WindowPadding: Equatable {
        let topLeft: UInt32
        let bottomRight: UInt32

        var cliValue: String {
            if topLeft == bottomRight {
                return "\(topLeft)"
            }
            return "\(topLeft),\(bottomRight)"
        }
    }

    struct ThemeName: Equatable {
        let value: String

        init(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            precondition(!trimmed.isEmpty, "ghostty theme name must be non-empty")
            self.value = trimmed
        }
    }

    struct Initialization: Equatable {
        let themeName: ThemeName
        let cursorStyle: CursorStyle
        let windowPaddingX: WindowPadding
        let windowPaddingY: WindowPadding
        let windowPaddingBalance: WindowPaddingBalance
        let windowPaddingColor: WindowPaddingColor

        var normalizedThemeName: String {
            themeName.value
        }

        var cliArguments: [String] {
            var arguments: [String] = []
            arguments.append("--theme=\(normalizedThemeName)")
            arguments.append("--cursor-style=\(cursorStyle.rawValue)")
            arguments.append("--window-padding-x=\(windowPaddingX.cliValue)")
            arguments.append("--window-padding-y=\(windowPaddingY.cliValue)")
            arguments.append("--window-padding-balance=\(windowPaddingBalance.rawValue)")
            arguments.append("--window-padding-color=\(windowPaddingColor.rawValue)")
            return arguments
        }

        var configString: String {
            cliArguments.map { argument in
                guard argument.hasPrefix("--") else { return argument }
                return String(argument.dropFirst(2))
            }.joined(separator: "\n")
        }

        static func withTheme(_ themeName: String) -> Initialization {
            Initialization(
                themeName: ThemeName(themeName),
                cursorStyle: iOSInitialization.cursorStyle,
                windowPaddingX: iOSInitialization.windowPaddingX,
                windowPaddingY: iOSInitialization.windowPaddingY,
                windowPaddingBalance: iOSInitialization.windowPaddingBalance,
                windowPaddingColor: iOSInitialization.windowPaddingColor
            )
        }
    }

    // Ghostty defaults are set explicitly so runtime behavior is deterministic
    // and all knobs live in one place. Theme name is read from persisted user
    // preference once at first access; defaults to "Catppuccin Mocha" when unset.
    static let iOSInitialization: Initialization = {
        Initialization(
            themeName: ThemeName(AgenTTYThemeSelection.persistedThemeName()),
            cursorStyle: .bar,
            windowPaddingX: .init(topLeft: 2, bottomRight: 2),
            windowPaddingY: .init(topLeft: 2, bottomRight: 2),
            windowPaddingBalance: .balanced,
            windowPaddingColor: .background
        )
    }()
}
