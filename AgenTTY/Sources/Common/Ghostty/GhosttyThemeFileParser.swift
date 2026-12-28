import SwiftUI

enum GhosttyThemeFileParser {
    static func namedColors(in content: String) -> [String: Color] {
        var colors: [String: Color] = [:]
        for line in content.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let color = color(hex: parts[1]) else { continue }
            colors[parts[0]] = color
        }
        return colors
    }

    private static func color(hex: String) -> Color? {
        let digits = hex.trimmingPrefix("#")
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
