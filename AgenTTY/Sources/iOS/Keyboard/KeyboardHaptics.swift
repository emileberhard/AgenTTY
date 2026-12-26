import SwiftUI
import UIKit

@MainActor
enum KeyboardHapticEvent {
    case keyCharacter
    case keyModifier
    case keyAction
    case keyRepeat
    case directionStepTick
    case spacebarQuickMenuPop
    case directionSpeedLevelOne
    case directionSpeedLevelTwo
    case directionSpeedLevelThree
    case modifierSlideLockActivation
    case modifierSlideLockConfirmationLead
    case modifierSlideLockConfirmation
    case selectionChanged
    case touchSelectionStart
    case dictationStartTouchDown
    case dictationStopTouchDown
}

@MainActor
final class AppHaptics {
    static let shared = AppHaptics()

    private struct Generators {
        let medium: UIImpactFeedbackGenerator
        let heavy: UIImpactFeedbackGenerator
        let rigid: UIImpactFeedbackGenerator
        let selection: UISelectionFeedbackGenerator

        init(view: UIView) {
            medium = UIImpactFeedbackGenerator(style: .medium, view: view)
            heavy = UIImpactFeedbackGenerator(style: .heavy, view: view)
            rigid = UIImpactFeedbackGenerator(style: .rigid, view: view)
            selection = UISelectionFeedbackGenerator(view: view)
        }
    }

    private static let keepWarmInterval: TimeInterval = 0.75

    private weak var attachedView: UIView?
    private var generators: Generators?
    private var isInteractiveSessionActive = false
    private var keepWarmTimer: Timer?

    private init() {}

    func attach(to view: UIView) {
        guard attachedView !== view else { return }
        attachedView = view
        if isInteractiveSessionActive {
            generators = Generators(view: view)
            warmAllGenerators()
            startKeepWarmTimer()
        } else {
            generators = nil
        }
    }

    func detach(from view: UIView) {
        guard attachedView === view else { return }
        keepWarmTimer?.invalidate()
        keepWarmTimer = nil
        generators = nil
        attachedView = nil
    }

    func beginInteractiveSession() {
        isInteractiveSessionActive = true
        if generators == nil, let attachedView {
            generators = Generators(view: attachedView)
        }
        guard generators != nil else { return }
        warmAllGenerators()
        startKeepWarmTimer()
    }

    private func startKeepWarmTimer() {
        guard keepWarmTimer == nil else { return }
        let timer = Timer(timeInterval: Self.keepWarmInterval, repeats: true) { _ in
            Task { @MainActor in
                Self.shared.warmAllGenerators()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keepWarmTimer = timer
    }

    func endInteractiveSession() {
        isInteractiveSessionActive = false
        keepWarmTimer?.invalidate()
        keepWarmTimer = nil
        generators = nil
    }

    func play(_ event: KeyboardHapticEvent) {
        guard let generators else { return }
        switch event {
        case .keyCharacter:
            playPrepared(generators.rigid, intensity: 0.65)
        case .keyModifier:
            playPrepared(generators.rigid, intensity: 0.50)
        case .keyAction:
            playPrepared(generators.rigid, intensity: 0.62)
        case .keyRepeat:
            playPrepared(generators.rigid, intensity: 0.28)
        case .directionStepTick:
            playPrepared(generators.rigid, intensity: 0.30)
        case .spacebarQuickMenuPop:
            playPrepared(generators.heavy, intensity: 1.0)
        case .directionSpeedLevelOne:
            playPrepared(generators.medium, intensity: 0.90)
        case .directionSpeedLevelTwo:
            playPrepared(generators.rigid, intensity: 1.0)
        case .directionSpeedLevelThree:
            playPrepared(generators.heavy, intensity: 1.0)
        case .modifierSlideLockActivation:
            playPrepared(generators.medium, intensity: 0.65)
        case .modifierSlideLockConfirmationLead:
            playPrepared(generators.medium, intensity: 0.68)
        case .modifierSlideLockConfirmation:
            playPrepared(generators.heavy, intensity: 1.0)
        case .selectionChanged:
            generators.selection.selectionChanged()
            generators.selection.prepare()
        case .touchSelectionStart:
            playPrepared(generators.rigid, intensity: 0.42)
        case .dictationStartTouchDown:
            playPrepared(generators.rigid, intensity: 0.32)
        case .dictationStopTouchDown:
            playPrepared(generators.medium, intensity: 0.26)
        }
    }

    func play(_ event: KeyboardHapticEvent, thenRun action: @escaping @MainActor () -> Void) {
        play(event)
        Self.runAfter(.milliseconds(12), action)
    }

    func playKeyTap(style: KeyDefinition.KeyStyle) {
        switch style {
        case .character, .space:
            play(.keyCharacter)
        case .modifier:
            play(.keyModifier)
        case .action:
            play(.keyAction)
        }
    }

    func playModifierSlideLockConfirmation() {
        play(.modifierSlideLockConfirmationLead)
        Self.runAfter(.milliseconds(85)) { self.play(.modifierSlideLockConfirmation) }
    }

    private static func runAfter(_ delay: Duration, _ action: @escaping @MainActor () -> Void) {
        Task.immediate { @MainActor in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            action()
        }
    }

    private func warmAllGenerators() {
        guard let generators else { return }
        generators.medium.prepare()
        generators.heavy.prepare()
        generators.rigid.prepare()
        generators.selection.prepare()
    }

    private func playPrepared(_ generator: UIImpactFeedbackGenerator, intensity: CGFloat) {
        // No prepare() directly before the fire: without a time gap it gives no
        // latency benefit, and the keep-warm timer already holds readiness.
        generator.impactOccurred(intensity: intensity)
        generator.prepare()
    }
}

struct KeyboardHapticHostView: UIViewRepresentable {
    final class HostView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                AppHaptics.shared.detach(from: self)
            } else {
                AppHaptics.shared.attach(to: self)
            }
        }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: HostView, context: Context) {}

    static func dismantleUIView(_ uiView: HostView, coordinator: Void) {
        AppHaptics.shared.detach(from: uiView)
    }
}
