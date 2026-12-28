import Foundation
import GhosttyKit
import UIKit

extension GhosttyRuntime {
    func resolvedTheme(from config: ghostty_config_t) -> AppTheme.GhosttyResolvedTheme {
        func color(_ key: GhosttyNamedColorKey) -> UIColor? {
            var color = ghostty_config_color_s()
            let name = key.rawValue
            guard unsafe ghostty_config_get(config, &color, name, UInt(name.utf8.count)) else { return nil }
            return Self.uiColor(from: color)
        }

        let fallback = AppTheme.GhosttyResolvedTheme.fallback
        let foreground = color(.foreground) ?? fallback.foreground
        return AppTheme.GhosttyResolvedTheme(
            background: color(.background) ?? fallback.background,
            foreground: foreground,
            selectionBackground: color(.selectionBackground) ?? foreground,
            cursorColor: color(.cursorColor) ?? foreground,
            palette: unsafe ansiPalette(from: config)
        )
    }

    func logConfigDiagnostics(config: ghostty_config_t, context: String) -> Bool {
        let count = unsafe ghostty_config_diagnostics_count(config)
        for index in 0..<count {
            guard let message = unsafe ghostty_config_get_diagnostic(config, index).message else { continue }
            EsmaLog.ghostty.error(
                "\(context, privacy: .public) diagnostic[\(index)]: \(unsafe String(cString: message), privacy: .public)"
            )
        }
        return count == 0
    }

    private func ansiPalette(from config: ghostty_config_t) -> [UIColor] {
        var palette = ghostty_config_palette_s()
        let name = "palette"
        guard unsafe ghostty_config_get(config, &palette, name, UInt(name.utf8.count)) else { return [] }
        return withUnsafeBytes(of: palette.colors) { raw in
            unsafe raw.bindMemory(to: ghostty_config_color_s.self).prefix(16).map(Self.uiColor(from:))
        }
    }

    private static func uiColor(from color: ghostty_config_color_s) -> UIColor {
        UIColor(
            red: CGFloat(color.r) / 255,
            green: CGFloat(color.g) / 255,
            blue: CGFloat(color.b) / 255,
            alpha: 1
        )
    }
}
