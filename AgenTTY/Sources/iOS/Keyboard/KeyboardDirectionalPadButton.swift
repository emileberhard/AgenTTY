import Foundation
import SwiftUI

private enum DirectionPadDirection: Hashable {
    case up
    case down
    case left
    case right

    var action: KeyAction {
        switch self {
        case .up: .arrowUp
        case .down: .arrowDown
        case .left: .arrowLeft
        case .right: .arrowRight
        }
    }

    var chevronName: String {
        switch self {
        case .up: "chevron.up"
        case .down: "chevron.down"
        case .left: "chevron.left"
        case .right: "chevron.right"
        }
    }

    func offset(distance: CGFloat) -> CGSize {
        switch self {
        case .up: CGSize(width: 0, height: -distance)
        case .down: CGSize(width: 0, height: distance)
        case .left: CGSize(width: -distance, height: 0)
        case .right: CGSize(width: distance, height: 0)
        }
    }
}

private enum DirectionPadSpeedTier: Int, Comparable {
    case first = 1
    case second = 2
    case third = 3

    static func < (lhs: DirectionPadSpeedTier, rhs: DirectionPadSpeedTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var baseRatePerSecond: Double {
        switch self {
        case .first: 1
        case .second: 6
        case .third: 11
        }
    }
}

private struct DirectionPadMovement: Equatable {
    let direction: DirectionPadDirection
    let speed: DirectionPadSpeedTier
}

struct DirectionalPadKeyButton: View {
    let definition: KeyDefinition
    let width: CGFloat
    let keyHeight: CGFloat
    let keyboardState: KeyboardState
    let inputRouter: TerminalInputRouter
    let visualInvalidationGeneration: UInt64

    @State private var isPressed = false
    @State private var movement: DirectionPadMovement?
    @State private var waitingForInitialRepeat = false
    @State private var repeatEngine = KeyboardRepeatEngine()
    private let cornerRadius: CGFloat = 5
    private let expandedScale: CGFloat = 0.85
    private let deadZoneRadiusBase: CGFloat = 30
    private let maxDistanceForRateGainBase: CGFloat = 150
    private let speedTierPullDistanceMultiplier: CGFloat = 1.20
    private let repeatInitialDelay: TimeInterval = 1.0
    private let chevronTrailSpacingBase: CGFloat = 16
    private let secondChevronThreshold: CGFloat = 1.0 / 3.0
    private let thirdChevronThreshold: CGFloat = 2.0 / 3.0

    private let armSpreadBase: CGFloat = 62
    private let expandedDiameterBase: CGFloat = 185
    private let expandedStrokeLineWidthBase: CGFloat = 1
    private let expandedOuterShadowRadiusBase: CGFloat = 12
    private let expandedOuterShadowYOffsetBase: CGFloat = 7
    private let idleChevronFontSizeBase: CGFloat = 18
    private let inactiveChevronFontSizeBase: CGFloat = 45
    private let activeChevronFontSizeBase: CGFloat = 52
    private let activeChevronGlowRadiusBase: CGFloat = 8

    private let shapeSwapSpeed: Animation = .easeOut(duration: 0.04)
    private let expandSpeed: Animation = .snappy(duration: 0.15)

    private var deadZoneRadius: CGFloat { deadZoneRadiusBase * expandedScale }
    private var maxDistanceForRateGain: CGFloat {
        maxDistanceForRateGainBase * expandedScale * speedTierPullDistanceMultiplier
    }
    private var chevronTrailSpacing: CGFloat { chevronTrailSpacingBase * expandedScale }
    private var armSpread: CGFloat { armSpreadBase * expandedScale }
    private var expandedDiameter: CGFloat { expandedDiameterBase * expandedScale }
    private var expandedStrokeLineWidth: CGFloat { expandedStrokeLineWidthBase * expandedScale }
    private var expandedOuterShadowRadius: CGFloat { expandedOuterShadowRadiusBase * expandedScale }
    private var expandedOuterShadowYOffset: CGFloat { expandedOuterShadowYOffsetBase * expandedScale }
    private var idleChevronFontSize: CGFloat { idleChevronFontSizeBase * expandedScale }
    private var inactiveChevronFontSize: CGFloat { inactiveChevronFontSizeBase * expandedScale }
    private var activeChevronFontSize: CGFloat { activeChevronFontSizeBase * expandedScale }
    private var activeChevronGlowRadius: CGFloat { activeChevronGlowRadiusBase * expandedScale }

    var body: some View {
        let _ = visualInvalidationGeneration

        ZStack {
            if isPressed {
                Circle()
                    .fill(.clear)
                    .glassEffect(AppTheme.glass(.clear), in: .circle)
                    .overlay(Circle().stroke(AppTheme.surfaceOrnamentStroke, lineWidth: expandedStrokeLineWidth))
                    .frame(width: expandedDiameter, height: expandedDiameter)
                    .shadow(
                        color: .black.opacity(0.24),
                        radius: expandedOuterShadowRadius,
                        x: 0,
                        y: expandedOuterShadowYOffset
                    )

                expandedArrows
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(AppTheme.keyModifierIdle)
                    .shadow(color: AppTheme.keyShadow, radius: 0, x: 0, y: 1)
                    .frame(width: width, height: keyHeight)

                idleChevrons
            }
        }
        .frame(width: width, height: keyHeight)
        .contentShape(.rect)
        .zIndex(VisualLayering.KeyboardKeys.dpadExpanded)
        .animation(shapeSwapSpeed, value: isPressed)
        .animation(expandSpeed, value: isPressed)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged(handleDragChanged)
                .onEnded { _ in endPress() }
        )
        .animation(.interpolatingSpring(stiffness: 400, damping: 22), value: movement?.direction)
        .onChange(of: keyboardState.pressCancellationGeneration) { _, _ in
            endPress()
        }
        .onDisappear {
            endPress()
        }
    }

    // MARK: - Idle

    private var idleChevrons: some View {
        Image(systemName: "dpad")
            .font(.system(size: idleChevronFontSize, weight: .semibold, design: .default))
            .foregroundStyle(AppTheme.primaryText)
    }

    // MARK: - Expanded Arrows

    private var expandedArrows: some View {
        ZStack {
            ForEach(
                [DirectionPadDirection.up, .down, .left, .right],
                id: \.self
            ) { direction in
                directionArrow(direction)
                    .offset(direction.offset(distance: armSpread))
            }
        }
    }

    private func directionArrow(_ direction: DirectionPadDirection) -> some View {
        let isActive = direction == movement?.direction
        let chevronCount = isActive ? (movement?.speed.rawValue ?? 1) : 1
        return ZStack {
            ForEach(Array((0..<chevronCount).reversed()), id: \.self) { index in
                Image(systemName: direction.chevronName)
                    .font(.system(size: isActive ? activeChevronFontSize : inactiveChevronFontSize, weight: .heavy))
                    .offset(direction.offset(distance: CGFloat(index) * chevronTrailSpacing))
                    .opacity(chevronOpacity(for: index, isActive: isActive))
            }
        }
            .foregroundStyle(isActive ? AppTheme.dpadActiveArrow : AppTheme.dpadInactiveArrow)
            .scaleEffect(isActive ? 1.15 : 1.0)
            .shadow(color: isActive ? AppTheme.dpadActiveGlow : .clear, radius: activeChevronGlowRadius)
            .allowsHitTesting(false)
    }

    private func chevronOpacity(for index: Int, isActive: Bool) -> Double {
        guard isActive else { return 1 }
        switch index {
        case 0:
            return 1
        case 1:
            return 0.8
        default:
            return 0.6
        }
    }

    // MARK: - Gesture Handling

    private func handleDragChanged(_ value: DragGesture.Value) {
        guard keyboardState.isInputEnabled else { return }

        if !isPressed {
            isPressed = true
            inputRouter.setDirectionalPadInteractionActive(true)
            AppHaptics.shared.playKeyTap(style: definition.style)
        }

        guard let next = movement(at: value.location) else {
            stopMoving()
            return
        }

        guard next != movement else { return }
        let previous = movement
        movement = next
        if let previous, previous.direction == next.direction {
            if next.speed > previous.speed {
                emitSpeedTierHaptic(next.speed)
            }
            guard waitingForInitialRepeat, next.speed >= .second else { return }
        } else {
            emitSpeedTierHaptic(next.speed)
            emitDirectionPress(next.direction)
        }
        startRepeatTimer(for: next)
    }

    private func emitDirectionPress(_ direction: DirectionPadDirection) {
        AppHaptics.shared.play(.directionStepTick)
        inputRouter.handleKeyAction(direction.action, keyboardState: keyboardState)
    }

    private func emitSpeedTierHaptic(_ speedTier: DirectionPadSpeedTier) {
        switch speedTier {
        case .first:
            AppHaptics.shared.play(.directionSpeedLevelOne)
        case .second:
            AppHaptics.shared.play(.directionSpeedLevelTwo)
        case .third:
            AppHaptics.shared.play(.directionSpeedLevelThree)
        }
    }

    private func endPress() {
        isPressed = false
        inputRouter.setDirectionalPadInteractionActive(false)
        stopMoving()
    }

    private func stopMoving() {
        movement = nil
        waitingForInitialRepeat = false
        repeatEngine.stop()
    }

    private func movement(at location: CGPoint) -> DirectionPadMovement? {
        let center = CGPoint(x: width / 2, y: keyHeight / 2)
        let deltaX = location.x - center.x
        let deltaY = location.y - center.y
        let magnitude = hypot(deltaX, deltaY)
        guard magnitude >= deadZoneRadius else { return nil }

        let direction: DirectionPadDirection
        if abs(deltaX) >= abs(deltaY) {
            direction = deltaX >= 0 ? .right : .left
        } else {
            direction = deltaY >= 0 ? .down : .up
        }
        return DirectionPadMovement(direction: direction, speed: speedTier(forDistanceFromCenter: magnitude))
    }

    private func startRepeatTimer(for initial: DirectionPadMovement) {
        waitingForInitialRepeat = initial.speed == .first
        repeatEngine.start(
            initialDelay: waitingForInitialRepeat ? repeatInitialDelay : 0,
            hapticMinimumInterval: nil
        ) { holdDuration in
            guard let movement = self.movement, movement.direction == initial.direction,
                  self.isPressed, self.keyboardState.isInputEnabled else { return nil }
            self.waitingForInitialRepeat = false
            let interval = KeyRepeatBehavior.acceleratedInterval(
                baseRatePerSecond: movement.speed.baseRatePerSecond,
                holdDuration: holdDuration
            )
            self.emitDirectionPress(movement.direction)
            return RepeatTickStep(nextDelay: interval, emitsHaptic: false)
        }
    }

    private func distanceProgress(for distanceFromCenter: CGFloat) -> CGFloat {
        let distanceBeyondTrigger = max(distanceFromCenter - deadZoneRadius, 0)
        guard maxDistanceForRateGain > 0 else { return 1 }
        return min(distanceBeyondTrigger / maxDistanceForRateGain, 1)
    }

    private func speedTier(forDistanceFromCenter distanceFromCenter: CGFloat) -> DirectionPadSpeedTier {
        let progress = distanceProgress(for: distanceFromCenter)
        if progress < secondChevronThreshold {
            return .first
        }
        if progress < thirdChevronThreshold {
            return .second
        }
        return .third
    }
}
