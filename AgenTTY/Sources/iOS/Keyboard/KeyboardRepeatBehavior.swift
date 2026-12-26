import Foundation

enum KeyRepeatBehavior {
    case standard
    case acceleratedBackspace

    var initialDelay: TimeInterval {
        switch self {
        case .standard: 0.45
        case .acceleratedBackspace: 0.25
        }
    }

    var hapticMinimumInterval: TimeInterval? {
        switch self {
        case .standard: nil
        case .acceleratedBackspace: 0.045
        }
    }

    func interval(forHoldDuration holdDuration: TimeInterval) -> TimeInterval {
        switch self {
        case .standard: 0.065
        case .acceleratedBackspace: Self.acceleratedInterval(baseRatePerSecond: 14, holdDuration: holdDuration)
        }
    }

    static func acceleratedInterval(baseRatePerSecond: Double, holdDuration: TimeInterval) -> TimeInterval {
        let progress = min(max(holdDuration, 0), 10) / 10
        let easedProgress = (exp(2.4 * progress) - 1) / (exp(2.4) - 1)
        let multiplier = 1 + 9 * easedProgress
        return 1 / (baseRatePerSecond * multiplier)
    }
}

extension KeyAction {
    var repeatBehavior: KeyRepeatBehavior? {
        switch self {
        case .backspace:
            .acceleratedBackspace
        case .character, .space, .arrowUp, .arrowDown, .arrowLeft, .arrowRight:
            .standard
        case .enter, .dictation, .shift, .ctrl, .alt, .symbolLayer, .directionPad, .escape, .tab:
            nil
        }
    }
}
