import Foundation
import GhosttyKit
import UIKit

extension GhosttyRuntime {
    func applyResolvedIOSThemeColors(from config: ghostty_config_t) {
        let resolvedTheme = unsafe buildResolvedGhosttyTheme(from: config)
        AppTheme.applyGhosttyResolvedTheme(resolvedTheme)
        setTerminalBackgroundColor(resolvedTheme.background)

        let foregroundHex = Self.hexString(from: resolvedTheme.foreground)
        let selectionHex = Self.hexString(from: resolvedTheme.selectionBackground)
        let cursorHex = Self.hexString(from: resolvedTheme.cursorColor)
        EsmaLog.ghostty.info(
            "resolved ghostty iOS theme colors: palette=\(resolvedTheme.palette.count, privacy: .public) background=#\(Self.hexString(from: resolvedTheme.background), privacy: .public) foreground=#\(foregroundHex, privacy: .public) selection=#\(selectionHex, privacy: .public) cursor=#\(cursorHex, privacy: .public)"
        )
    }

    struct GhosttyConfigColorLookupResult {
        let key: String
        let didResolve: Bool
        let color: ghostty_config_color_s
    }

    struct DiscoveredThemeFileData {
        let palette: [UIColor]

        static let empty = DiscoveredThemeFileData(palette: [])
    }

    func resolveColorLookup(forRawKey key: String, in config: ghostty_config_t) -> GhosttyConfigColorLookupResult {
        var color = ghostty_config_color_s()
        let didResolve = unsafe ghostty_config_get(
            config,
            &color,
            key,
            UInt(key.lengthOfBytes(using: .utf8))
        )
        return GhosttyConfigColorLookupResult(key: key, didResolve: didResolve, color: color)
    }

    func buildResolvedGhosttyTheme(from config: ghostty_config_t, themeName: String? = nil) -> AppTheme.GhosttyResolvedTheme {
        func resolve(_ key: GhosttyNamedColorKey) -> UIColor? {
            let lookup = unsafe resolveColorLookup(forRawKey: key.rawValue, in: config)
            return lookup.didResolve ? Self.uiColor(from: lookup.color) : nil
        }

        let background = resolve(.background)
        let foreground = resolve(.foreground)
        if background == nil || foreground == nil {
            EsmaLog.ghostty.error(
                "falling back to default base colors: background_resolved=\(background != nil, privacy: .public) foreground_resolved=\(foreground != nil, privacy: .public)"
            )
            assertionFailure("missing required Ghostty base colors after config finalize")
        }

        let fallbackTheme = AppTheme.GhosttyResolvedTheme.fallback
        let resolvedForeground = foreground ?? fallbackTheme.foreground
        return AppTheme.GhosttyResolvedTheme(
            background: background ?? fallbackTheme.background,
            foreground: resolvedForeground,
            selectionBackground: resolve(.selectionBackground) ?? resolvedForeground,
            cursorColor: resolve(.cursorColor) ?? resolvedForeground,
            palette: discoverThemeFileData(themeName: themeName).palette
        )
    }

    func discoverThemeFileData(themeName: String? = nil) -> DiscoveredThemeFileData {
        let trimmedThemeName = (themeName ?? AgenTTYGhosttyConfig.iOSInitialization.normalizedThemeName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedThemeName.isEmpty else {
            return .empty
        }

        if let cached = cachedDiscoveredThemeFileData(named: trimmedThemeName) {
            return cached
        }

        guard let resourcesDir = unsafe getenv("GHOSTTY_RESOURCES_DIR") else {
            return .empty
        }

        let resourcesURL = URL(fileURLWithPath: unsafe String(cString: resourcesDir), isDirectory: true)
        let themeURL = resourcesURL
            .appendingPathComponent("themes", isDirectory: true)
            .appendingPathComponent(trimmedThemeName, isDirectory: false)

        let content: String
        do {
            content = try String(contentsOf: themeURL, encoding: .utf8)
        } catch {
            EsmaLog.ghostty.error(
                "failed to read bundled ghostty theme file at \(themeURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .empty
        }

        let parsedTheme = GhosttyThemeFileParser.parse(content: content)
        var palette: [UIColor] = []
        while let color = parsedTheme.paletteHexByIndex[palette.count].flatMap(Self.uiColor(fromHex:)) {
            palette.append(color)
        }

        let discovered = DiscoveredThemeFileData(palette: palette)
        cacheDiscoveredThemeFileData(discovered, named: trimmedThemeName)
        return discovered
    }

    func logConfigDiagnostics(
        config: ghostty_config_t,
        context: String,
        failOnDiagnostics: Bool
    ) -> Bool {
        let diagnosticsCount = unsafe ghostty_config_diagnostics_count(config)
        if diagnosticsCount == 0 {
            return true
        }

        for index in 0..<diagnosticsCount {
            let diagnostic = unsafe ghostty_config_get_diagnostic(config, index)
            guard let message = unsafe diagnostic.message else { continue }
            EsmaLog.ghostty.error(
                "\(context, privacy: .public) diagnostic[\(index)]: \(unsafe String(cString: message), privacy: .public)"
            )
        }

        return !failOnDiagnostics
    }

    static func uiColor(from color: ghostty_config_color_s) -> UIColor {
        UIColor(
            red: CGFloat(color.r) / 255.0,
            green: CGFloat(color.g) / 255.0,
            blue: CGFloat(color.b) / 255.0,
            alpha: 1
        )
    }

    static func hexString(from color: UIColor) -> String {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if unsafe color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return unsafe String(
                format: "%02X%02X%02X",
                Int(round(r * 255)),
                Int(round(g * 255)),
                Int(round(b * 255))
            )
        }

        var white: CGFloat = 0
        if unsafe color.getWhite(&white, alpha: &a) {
            let component = Int(round(white * 255))
            return unsafe String(format: "%02X%02X%02X", component, component, component)
        }

        return "000000"
    }

    static func uiColor(fromHex rawValue: String) -> UIColor? {
        guard let rgb = GhosttyThemeFileParser.parseRGBComponents(hex: rawValue) else {
            return nil
        }
        return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }

    static func string(from pointer: UnsafePointer<CChar>?, len: UInt) -> String {
        guard let pointer = unsafe pointer else {
            return "<null>"
        }
        let data = unsafe Data(bytes: UnsafeRawPointer(pointer), count: Int(len))
        return String(decoding: data, as: UTF8.self)
    }

    static func nullTerminatedString(from pointer: UnsafePointer<CChar>?) -> String {
        guard let pointer = unsafe pointer else {
            return "<null>"
        }
        return unsafe String(cString: pointer)
    }

}
