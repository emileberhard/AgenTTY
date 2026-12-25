import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class KeyboardState {
    private(set) var layer: KeyboardLayer = .letters
    private(set) var shiftState: ShiftState = .lowercase
    private var heldModifiers: Set<ModifierKey> = []
    private var lockedModifiers: Set<ModifierKey> = []
    private(set) var isInputEnabled = true
    private(set) var isKeyboardHidden = false
    private(set) var pressCancellationGeneration: UInt64 = 0
    private(set) var visualInvalidationGeneration: UInt64 = 0
    private(set) var modifierSlidePreviewBaseText: String?
    private(set) var modifierSlidePreviewTargetText: String?
    private(set) var modifierSlidePreviewAnchorX: CGFloat?
    private var modifierHintElevatedRows: Set<Int> = []
    private var calloutRows: [String: Int] = [:]

    @ObservationIgnored
    private var pendingModifierTaps: [ModifierKey: TimeInterval] = [:]
    @ObservationIgnored
    private var lifecycleUndo: LifecycleUndo = .none
    @ObservationIgnored
    private var slideChordTargetsByKeyID: [String: SlideChordTarget] = [:]
    @ObservationIgnored
    private var hasPendingSpacePress = false
    private static let frameComparisonTolerance: CGFloat = 0.5
    private static let anchorComparisonTolerance: CGFloat = 0.25

    var isUppercase: Bool {
        shiftState != .lowercase || isModifierHeld(.shift)
    }

    var activeChordModifiers: Set<ModifierKey> {
        var active = heldModifiers.union(lockedModifiers)
        if shiftState == .shifted {
            active.insert(.shift)
        }
        return active
    }

    var isModifierSlideChordSessionActive: Bool {
        !heldModifiers.isEmpty
    }

    func isModifierHeld(_ modifier: ModifierKey) -> Bool {
        heldModifiers.contains(modifier)
    }

    func isModifierActive(_ modifier: ModifierKey) -> Bool {
        modifier == .shift ? isUppercase : isModifierHeld(modifier) || lockedModifiers.contains(modifier)
    }

    func isModifierLocked(_ modifier: ModifierKey) -> Bool {
        if modifier == .shift {
            return shiftState == .capsLock
        }
        return lockedModifiers.contains(modifier)
    }

    func consumeShift() {
        if shiftState == .shifted {
            shiftState = .lowercase
        }
    }

    func handleModifierTap(_ modifier: ModifierKey) {
        switch modifier {
        case .shift:
            shiftState = shiftState == .lowercase ? .shifted : .lowercase
        case .ctrl, .alt:
            if lockedModifiers.contains(modifier) {
                lockedModifiers.remove(modifier)
            }
        }
    }

    func lockModifierFromSlideGesture(_ modifier: ModifierKey) {
        switch modifier {
        case .shift:
            shiftState = .capsLock
        case .ctrl, .alt:
            if !lockedModifiers.contains(modifier) {
                lockedModifiers.insert(modifier)
            }
        }
    }

    func beginModifierHold(_ modifier: ModifierKey) {
        guard !isModifierHeld(modifier) else { return }
        pendingModifierTaps[modifier] = ProcessInfo.processInfo.systemUptime
        heldModifiers.insert(modifier)
        setModifierSlidePreview(modifier: modifier, target: nil)
    }

    func cancelPendingModifierTaps() {
        guard !pendingModifierTaps.isEmpty else { return }
        pendingModifierTaps.removeAll(keepingCapacity: true)
    }

    func releaseModifierForTap(_ modifier: ModifierKey) {
        let start = pendingModifierTaps[modifier]
        endModifierHold(modifier)
        if let start, ProcessInfo.processInfo.systemUptime - start < 0.3 {
            handleModifierTap(modifier)
        }
    }

    func endModifierHold(_ modifier: ModifierKey) {
        guard isModifierHeld(modifier) else { return }
        heldModifiers.remove(modifier)
        pendingModifierTaps[modifier] = nil
        if heldModifiers.isEmpty {
            clearModifierSlidePreview()
        }
    }

    func toggleSymbols() {
        layer = layer == .letters ? .symbols : .letters
        if !modifierHintElevatedRows.isEmpty {
            modifierHintElevatedRows.removeAll()
        }
    }

    func hideKeyboard() {
        suppressLifecycleUndo()
        guard !isKeyboardHidden else { return }
        isKeyboardHidden = true
    }

    func showKeyboard() {
        guard isKeyboardHidden else { return }
        isKeyboardHidden = false
    }

    func handleAppBecameActive() {
        guard !isInputEnabled else { return }
        isInputEnabled = true
    }

    func handleAppWillDeactivate() {
        guard isInputEnabled else { return }
        isInputEnabled = false
        cancelActiveInteractions()
    }

    func invalidateVisualsForThemeChange() {
        visualInvalidationGeneration &+= 1
    }

    func elevateModifierHintRow(_ rowIndex: Int) {
        guard rowIndex >= 0 else { return }
        guard !modifierHintElevatedRows.contains(rowIndex) else { return }
        modifierHintElevatedRows.insert(rowIndex)
    }

    func clearModifierHintRowElevation(_ rowIndex: Int) {
        guard rowIndex >= 0 else { return }
        guard modifierHintElevatedRows.contains(rowIndex) else { return }
        modifierHintElevatedRows.remove(rowIndex)
    }

    func isModifierHintRowElevated(_ rowIndex: Int) -> Bool {
        modifierHintElevatedRows.contains(rowIndex)
    }

    private enum LifecycleUndo {
        case none
        case candidate(TimeInterval)
        case suppressed
    }

    func recordLifecycleUndoCandidate(for action: KeyAction) {
        if case .suppressed = lifecycleUndo { return }
        switch action {
        case .character, .space:
            lifecycleUndo = .candidate(ProcessInfo.processInfo.systemUptime)
        default:
            lifecycleUndo = .none
        }
    }

    func clearLifecycleUndoCandidate() {
        if case .candidate = lifecycleUndo {
            lifecycleUndo = .none
        }
    }

    /// Unmounting `InAppKeyboardView` runs the same deactivation path that
    /// auto-sends a backspace after an accidental home-indicator swipe. Hiding
    /// the keyboard and switching to the system keyboard both unmount it
    /// deliberately, so they must arm this suppression instead of relying on
    /// the incidental ordering of `executeAction` and `onDisappear`.
    func suppressLifecycleUndo() {
        lifecycleUndo = .suppressed
    }

    func consumeLifecycleUndoCandidate(within window: TimeInterval) -> Bool {
        defer { lifecycleUndo = .none }
        guard case .candidate(let time) = lifecycleUndo else { return false }
        return ProcessInfo.processInfo.systemUptime - time <= window
    }

    func beginPendingSpacePress() {
        guard !hasPendingSpacePress else { return }
        hasPendingSpacePress = true
    }

    func takePendingSpacePress() -> Bool {
        guard hasPendingSpacePress else { return false }
        hasPendingSpacePress = false
        return true
    }

    func clearPendingSpacePress() {
        guard hasPendingSpacePress else { return }
        hasPendingSpacePress = false
    }

    func beginKeyCallout(id: String, rowIndex: Int) {
        guard calloutRows[id] != rowIndex else { return }
        calloutRows[id] = rowIndex
    }

    func endKeyCallout(id: String) {
        guard calloutRows[id] != nil else { return }
        calloutRows[id] = nil
    }

    func hasActiveKeyCallout(in rowIndex: Int) -> Bool {
        calloutRows.values.contains(rowIndex)
    }

    func updateSlideChordTarget(
        id: String,
        action: KeyAction,
        style: KeyDefinition.KeyStyle,
        label: String,
        frame: CGRect
    ) {
        guard frame.width > 0, frame.height > 0 else { return }

        if let existing = slideChordTargetsByKeyID[id],
           existing.action == action,
           existing.style == style,
           existing.label == label,
           existing.frame.isApproximatelyEqual(to: frame, tolerance: Self.frameComparisonTolerance) {
            return
        }

        slideChordTargetsByKeyID[id] = SlideChordTarget(id: id, action: action, style: style, label: label, frame: frame)
    }

    func removeSlideChordTarget(id: String) {
        guard slideChordTargetsByKeyID[id] != nil else { return }
        slideChordTargetsByKeyID.removeValue(forKey: id)
    }

    func setModifierSlidePreview(modifier: ModifierKey, target: SlideChordTarget?) {
        modifierSlidePreviewBaseText = "\(Self.modifierPreviewLabel(modifier)) +"
        if let target {
            modifierSlidePreviewTargetText = Self.targetPreviewLabel(target)
        }
    }

    func setModifierSlidePreviewAnchorX(_ x: CGFloat?) {
        guard let x else {
            guard modifierSlidePreviewAnchorX != nil else { return }
            modifierSlidePreviewAnchorX = nil
            return
        }
        guard x.isFinite else { return }
        if let current = modifierSlidePreviewAnchorX,
           abs(current - x) <= Self.anchorComparisonTolerance {
            return
        }
        modifierSlidePreviewAnchorX = x
    }

    private func clearModifierSlidePreview() {
        modifierSlidePreviewBaseText = nil
        modifierSlidePreviewTargetText = nil
        modifierSlidePreviewAnchorX = nil
    }

    func modifierSlideChordTarget(
        at location: CGPoint,
        excludingKeyID: String
    ) -> SlideChordTarget? {
        var bestTarget: SlideChordTarget?
        var bestArea = CGFloat.greatestFiniteMagnitude

        for target in slideChordTargetsByKeyID.values {
            guard target.id != excludingKeyID else { continue }
            guard target.action.supportsModifierSlideChordTarget else { continue }
            guard target.frame.contains(location) else { continue }

            let area = target.frame.width * target.frame.height
            if area < bestArea {
                bestArea = area
                bestTarget = target
            }
        }

        return bestTarget
    }

    private func cancelActiveInteractions() {
        pressCancellationGeneration &+= 1
        clearPendingSpacePress()
        clearModifierSlidePreview()
        if !calloutRows.isEmpty {
            calloutRows.removeAll()
        }
        if !modifierHintElevatedRows.isEmpty {
            modifierHintElevatedRows.removeAll()
        }
        if !heldModifiers.isEmpty {
            heldModifiers.removeAll()
        }
        pendingModifierTaps.removeAll()
        consumeShift()
    }
}
