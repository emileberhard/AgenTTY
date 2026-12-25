import Foundation

enum TerminalParityKeyEncoder {
    static func encodeCharacter(
        _ char: String,
        isUppercase: Bool,
        modifiers: Set<ModifierKey>
    ) -> [UInt8] {
        let output = isUppercase ? char.uppercased() : char
        let basePayload: [UInt8]

        if modifiers.contains(.ctrl), let ctrlByte = ctrlComboByte(for: output) {
            basePayload = [ctrlByte]
        } else {
            basePayload = utf8Bytes(for: output)
        }

        if modifiers.contains(.alt) {
            return [0x1B] + basePayload
        }
        return basePayload
    }

    static func encodeNonCharacter(action: KeyAction, modifiers: Set<ModifierKey>) -> [UInt8]? {
        switch action {
        case .arrowUp:
            return encodeArrow(finalByte: 0x41, modifiers: modifiers)
        case .arrowDown:
            return encodeArrow(finalByte: 0x42, modifiers: modifiers)
        case .arrowRight:
            return encodeArrow(finalByte: 0x43, modifiers: modifiers)
        case .arrowLeft:
            return encodeArrow(finalByte: 0x44, modifiers: modifiers)
        case .tab:
            if modifiers == [.shift] { return [0x1B, 0x5B, 0x5A] }
            return encodeControlKey(0x09, modifiers: modifiers)
        case .enter:
            return encodeControlKey(0x0D, modifiers: modifiers)
        case .escape:
            return encodeControlKey(0x1B, modifiers: modifiers)
        case .backspace:
            return altPrefixed(modifiers.contains(.ctrl) ? 0x08 : 0x7F, modifiers: modifiers)
        case .space:
            return altPrefixed(modifiers.contains(.ctrl) ? 0x00 : 0x20, modifiers: modifiers)
        case .character, .shift, .ctrl, .alt, .symbolLayer, .dictation, .directionPad:
            return nil
        }
    }

    private static func encodeArrow(finalByte: UInt8, modifiers: Set<ModifierKey>) -> [UInt8] {
        guard let modifierCode = modifierCode(for: modifiers) else {
            return [0x1B, 0x5B, finalByte]
        }
        return [0x1B, 0x5B, 0x31, 0x3B, modifierCode + 0x30, finalByte]
    }

    private static func encodeControlKey(_ byte: UInt8, modifiers: Set<ModifierKey>) -> [UInt8] {
        guard modifiers != [.alt], let code = modifierCode(for: modifiers) else {
            return altPrefixed(byte, modifiers: modifiers)
        }
        return Array("\u{1B}[27;\(code);\(byte)~".utf8)
    }

    private static func altPrefixed(_ byte: UInt8, modifiers: Set<ModifierKey>) -> [UInt8] {
        modifiers.contains(.alt) ? [0x1B, byte] : [byte]
    }

    private static func modifierCode(for modifiers: Set<ModifierKey>) -> UInt8? {
        guard !modifiers.isEmpty else { return nil }
        var code: UInt8 = 1
        if modifiers.contains(.shift) { code += 1 }
        if modifiers.contains(.alt) { code += 2 }
        if modifiers.contains(.ctrl) { code += 4 }
        return code
    }

    private static func ctrlComboByte(for char: String) -> UInt8? {
        guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else {
            return nil
        }

        let value = scalar.value
        if value >= 0x41 && value <= 0x5A {
            return UInt8(value - 0x40)
        }
        if value >= 0x61 && value <= 0x7A {
            return UInt8(value - 0x60)
        }

        switch value {
        case 0x20, 0x32, 0x40: return 0x00 // space, 2, @
        case 0x2F, 0x37, 0x5F: return 0x1F // /, 7, _
        case 0x33, 0x5B: return 0x1B // 3, [
        case 0x34, 0x5C: return 0x1C // 4, \
        case 0x35, 0x5D: return 0x1D // 5, ]
        case 0x36, 0x5E, 0x7E: return 0x1E // 6, ^, ~
        case 0x38, 0x3F: return 0x7F // 8, ?
        case 0x30: return 0x30 // 0
        case 0x31: return 0x31 // 1
        case 0x39: return 0x39 // 9
        default: return nil
        }
    }

    private static func utf8Bytes(for text: String) -> [UInt8] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        return Array(normalized.utf8)
    }
}
