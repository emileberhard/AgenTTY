import CoreGraphics

enum VisualLayering {
    enum AppShell {
        static let terminalContent: Double = 0
        static let keyboardInset: Double = 10
        /// The key grid and the hidden shelf coexist briefly during the
        /// hide/show transition; the sliding grid stays above the shelf.
        static let keyboardSurfaceTransition: Double = 11
        static let dictationStatusOverlay: Double = 50
        static let statusBarBlackout: Double = 150
        static let inAppNotificationBanner: Double = 200
        static let topStatusChrome: Double = 300
        static let accessGate: Double = 400
    }

    enum KeyboardRows {
        private static let baseRowBandUpperBound: Double = 40

        static let bottomRowOverlayHost: Double = 100
        static let modifierHintElevatedRow: Double = 200
        static let keyCalloutElevatedRow: Double = 300


        static func resolvedZIndex(
            rowIndex: Int,
            rowCount: Int,
            isModifierHintElevated: Bool,
            hasActiveKeyCallout: Bool
        ) -> Double {
            // Lower rows get slightly higher depth inside elevated bands so
            // upward-extending affordances never slip under the rows above.
            if hasActiveKeyCallout {
                return keyCalloutElevatedRow + Double(rowIndex)
            }
            if isModifierHintElevated {
                return modifierHintElevatedRow + Double(rowIndex)
            }
            if rowIndex == rowCount - 1 {
                return bottomRowOverlayHost
            }
            return baseRowBandUpperBound - Double(rowIndex)
        }
    }

    enum KeyboardKeys {
        static let normal: Double = 0
        static let dpadExpanded: Double = 30
        static let spacebarOverlayHost: Double = 90
        static let keyCalloutActive: Double = 120

        static func resolvedZIndex(isSpacebarOverlayVisible: Bool, hasActiveKeyCallout: Bool) -> Double {
            if hasActiveKeyCallout {
                return keyCalloutActive
            }
            if isSpacebarOverlayVisible {
                return spacebarOverlayHost
            }
            return normal
        }
    }

    enum TerminalSurfaceUIKit {
        static let swipeMask: CGFloat = 100
        static let swipeSnapshot: CGFloat = 200
    }
}
