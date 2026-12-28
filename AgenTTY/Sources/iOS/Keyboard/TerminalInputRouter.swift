import AVFoundation
import Foundation
import Observation
import SwiftUI
import SpeechKit
import DictationLibrary
import UIKit

@MainActor
protocol TerminalInputSink: AnyObject {
    func sendTerminalBytes(_ bytes: [UInt8])
    var dictationDestination: TerminalBridge.DictationDestination? { get }
    func pasteClipboard(
        fallbackBytes: [UInt8],
        payload: @escaping @MainActor () async -> TerminalClipboardPastePayload?
    )
    func setDirectionalPadCursorStyle(active: Bool)
    func dismissConnectionRecovery()
    func retryActiveConnection()
    func retryNotificationSetup()
}

enum AgenTTYDictationAlert: Equatable {
    case microphoneAccessOff
    case manualPaste(String)
    case failed(String)

    var title: String {
        switch self {
        case .microphoneAccessOff: "Microphone Access Off"
        case .manualPaste: String(localized: "Copy Dictation?")
        case .failed: "Dictation Error"
        }
    }

    var message: String {
        switch self {
        case .microphoneAccessOff: "Allow microphone access in Settings to use dictation."
        case .manualPaste: String(localized: "AgenTTY couldn’t confirm the paste in the original shell. Check it before pasting manually.")
        case .failed(let message): message
        }
    }
}

@MainActor
@Observable
final class TerminalInputRouter {
    private enum DictationPause {
        case interruption
        case routeLoss
    }

    private struct DictationSession {
        let audioCapture: any DictationAudioCapture
        let dictation: RealtimeDictation?
        let writer: DictationRecordingWriter<String>
        let store: DictationRecordingStore<String>
        let capture: AgenTTYDictationLibrary.Capture
        let destination: TerminalBridge.DictationDestination?
        let accountMonitor: Task<Void, Never>?
    }

    private enum DictationPhase {
        case idle
        case arming(stopRequested: Bool)
        case recording(DictationSession, pause: DictationPause?)
        case processing(Task<Void, Never>)
    }

    private var dictationPhase = DictationPhase.idle
    var dictationAlert: AgenTTYDictationAlert?
    var lifetimeAccessController: AgenTTYLifetimeAccessController?
    var keyboardEncodingMode: KeyboardEncodingMode = .defaultShortcuts
    var hostConnectionPhase: AgenTTYHostConnectionPhase = .disconnected
    var hostConnectionMethod: AgenTTYHostConnectionMethod?
    private(set) var connectionRecoveryRequest: AgenTTYConnectionRecoveryRequest?
    var notificationIssue: AgenTTYNotificationIssue?

    var isDictationRecording: Bool {
        if case .recording = dictationPhase { true } else { false }
    }

    var isDictationProcessing: Bool {
        if case .processing = dictationPhase { true } else { false }
    }

    var isDictationCaptureActive: Bool {
        switch dictationPhase {
        case .arming, .recording: true
        case .idle, .processing: false
        }
    }

    var isDictationButtonActive: Bool {
        isDictationCaptureActive || isDictationProcessing
    }

    @ObservationIgnored
    private weak var sink: (any TerminalInputSink)?
    @ObservationIgnored
    private var realtimeRecordingStore: DictationRecordingStore<String>?
    @ObservationIgnored
    private var dictationInterruptionObserver: NSObjectProtocol?
    @ObservationIgnored
    private var dictationRouteChangeObserver: NSObjectProtocol?
    @ObservationIgnored
    private let audioSessionBoundary: any DictationAudioSessionBoundary
    @ObservationIgnored
    private let dictationLibrary: AgenTTYDictationLibrary
    @ObservationIgnored
    private let dictationBackend: @MainActor () throws -> AgenTTYDictation.Backend
    @ObservationIgnored
    private let makeAudioCapture: @MainActor (_ sampleRate: Int) -> any DictationAudioCapture
    @ObservationIgnored
    private var isDirectionalPadCursorStyleActive = false

    init(
        audioSessionBoundary: any DictationAudioSessionBoundary = SystemDictationAudioSessionBoundary(),
        dictationLibrary: AgenTTYDictationLibrary = .shared,
        dictationBackend: @escaping @MainActor () throws -> AgenTTYDictation.Backend = AgenTTYDictation.currentBackend,
        makeAudioCapture: @escaping @MainActor (_ sampleRate: Int) -> any DictationAudioCapture = AgenTTYRealtimeAudioCapture.init(sampleRate:)
    ) {
        self.audioSessionBoundary = audioSessionBoundary
        self.dictationLibrary = dictationLibrary
        self.dictationBackend = dictationBackend
        self.makeAudioCapture = makeAudioCapture
    }

    func attach(sink: any TerminalInputSink) {
        self.sink = sink
        sink.setDirectionalPadCursorStyle(active: isDirectionalPadCursorStyleActive)
    }

    func setDirectionalPadInteractionActive(_ active: Bool) {
        guard active != isDirectionalPadCursorStyleActive else { return }
        isDirectionalPadCursorStyleActive = active
        sink?.setDirectionalPadCursorStyle(active: active)
    }

    func handleKeyAction(_ action: KeyAction, keyboardState: KeyboardState) {
        if let modifier = action.modifierKey {
            keyboardState.handleModifierTap(modifier)
            return
        }

        keyboardState.cancelPendingModifierTaps()
        let modifiers = keyboardState.activeChordModifiers
        switch action {
        case .character(let char):
            let payload = TerminalParityKeyEncoder.encodeCharacter(
                char, isUppercase: keyboardState.isUppercase, modifiers: modifiers
            )
            if shouldHandleClipboardPaste(for: char, modifiers: modifiers) {
                sink?.pasteClipboard(fallbackBytes: payload, payload: TerminalClipboard.generalPastePayload)
            } else {
                sendBytes(payload)
            }
        case .symbolLayer:
            keyboardState.toggleSymbols()
        case .dictation:
            keyboardState.consumeShift()
            toggleDictation()
            return
        case .directionPad:
            // Directional pad emits concrete arrow actions and should not route directly.
            return
        case .backspace, .enter, .space, .tab, .escape, .arrowUp, .arrowDown, .arrowRight, .arrowLeft:
            if let payload = nonCharacterBytes(for: action, modifiers: modifiers) {
                sendBytes(payload)
            }
        case .shift, .ctrl, .alt:
            // Handled by modifier state logic before the switch; kept for exhaustiveness.
            return
        }
        keyboardState.consumeShift()
    }

    /// Routes a single hardware-keyboard event (iPad Magic Keyboard etc.) into the
    /// existing terminal byte encoder. Bypasses `KeyboardState` entirely: the
    /// slide-chord and shift-state machinery is virtual-keyboard-specific,
    /// and hardware keystrokes already arrive with explicit modifier flags.
    ///
    /// Cmd+V is handled separately via `UIKeyCommand` → `paste(_:)` on
    /// `TerminalSurfaceViewIOS`, which calls into the same async clipboard
    /// resolver as touch-paste. Cmd+Backspace is normalized by
    /// `HardwareKeyMapping` into the same modifier/action pair as Ctrl+Backspace.
    func handleHardwareKey(action: KeyAction, modifiers: Set<ModifierKey>) {
        switch action {
        case .character(let char):
            let payload = TerminalParityKeyEncoder.encodeCharacter(
                char,
                isUppercase: false,
                modifiers: modifiers
            )
            sendBytes(payload)

        case .backspace, .enter, .space, .tab, .escape,
             .arrowUp, .arrowDown, .arrowRight, .arrowLeft:
            if let payload = nonCharacterBytes(for: action, modifiers: modifiers) {
                sendBytes(payload)
            }

        case .dictation:
            // Caps Lock on iPad Magic Keyboard is bound to dictation toggle —
            // routes through the same record/transcribe path as the on-screen key.
            toggleDictation()

        case .shift, .ctrl, .alt, .symbolLayer, .directionPad:
            // Modifier-only and virtual-keyboard-only actions never originate
            // from hardware key events on this path.
            break
        }
    }

    // MARK: - Private

    private func nonCharacterBytes(for action: KeyAction, modifiers: Set<ModifierKey>) -> [UInt8]? {
        if keyboardEncodingMode == .defaultShortcuts,
           let shortcutBytes = customShortcutBytes(for: action, modifiers: modifiers) {
            return shortcutBytes
        }
        return TerminalParityKeyEncoder.encodeNonCharacter(action: action, modifiers: modifiers)
    }

    private func customShortcutBytes(for action: KeyAction, modifiers: Set<ModifierKey>) -> [UInt8]? {
        // Option+Left/Right mirrors Mac terminal word navigation.
        if modifiers == [.alt] {
            switch action {
            case .arrowLeft:
                return [0x1B, 0x62] // ESC b
            case .arrowRight:
                return [0x1B, 0x66] // ESC f
            default:
                break
            }
        }

        // Ctrl/Command+Left/Right jumps to line start/end in readline-style shells.
        if modifiers == [.ctrl] {
            switch action {
            case .backspace:
                return [0x15] // Ctrl+U delete-to-start-of-line
            case .arrowLeft:
                return [0x01] // Ctrl+A
            case .arrowRight:
                return [0x05] // Ctrl+E
            default:
                break
            }
        }

        return nil
    }

    private func sendBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        sink?.sendTerminalBytes(bytes)
    }

    func retryConnectionRecovery() {
        sink?.retryActiveConnection()
    }

    func dismissConnectionRecovery() {
        sink?.dismissConnectionRecovery()
    }

    func retryNotificationSetup() {
        sink?.retryNotificationSetup()
    }

    func updateConnectionRecoveryRequest(_ request: AgenTTYConnectionRecoveryRequest?) {
        connectionRecoveryRequest = request
    }

    private func shouldHandleClipboardPaste(for char: String, modifiers: Set<ModifierKey>) -> Bool {
        guard keyboardEncodingMode == .defaultShortcuts else { return false }
        guard modifiers.contains(.ctrl), !modifiers.contains(.alt) else { return false }
        return char.caseInsensitiveCompare("v") == .orderedSame
    }

    private func toggleDictation() {
        if isDictationCaptureActive {
            stopDictation()
        } else {
            startDictation()
        }
    }

    func startDictation() {
        guard case .idle = dictationPhase else { return }
        guard Self.isDictationAIEnabled else {
            let message = Self.dictationDisabledMessage
            EsmaLog.terminal.notice("dictation blocked: \(message, privacy: .public)")
            dictationAlert = .failed(message)
            return
        }

        dictationPhase = .arming(stopRequested: false)
        let destination = sink?.dictationDestination
        Task(priority: .userInitiated) { @MainActor [weak self] in
            await self?.armDictation(destination: destination)
        }
    }

    func stopDictation() {
        switch dictationPhase {
        case .arming:
            dictationPhase = .arming(stopRequested: true)
        case .recording:
            finishDictation(.completed)
        case .idle, .processing:
            break
        }
    }

    private enum DictationCaptureEnd {
        case completed
        case accountChanged
    }

    private func finishDictation(_ ending: DictationCaptureEnd) {
        guard case .recording(let session, _) = dictationPhase else { return }
        let capture = session.capture
        let dictation = session.dictation
        let destination = session.destination
        session.audioCapture.stop()
        deactivateAudioSession()

        dictationPhase = .processing(Task(priority: .userInitiated) { @MainActor [self] in
            async let originalSealed: Void = dictationLibrary.finishOriginal(capture)
            var recording: DictationRecording<String>?
            var messages: [String] = []
            defer {
                dictationPhase = .idle
                session.accountMonitor?.cancel()
            }
            do {
                do { recording = try await session.writer.finish() }
                catch {
                    if let incomplete = error as? IncompleteDictationRecording<String> { recording = incomplete.recording }
                    else if dictation == nil { throw error }
                }
                if ending == .accountChanged { throw DictationLibraryError.accountChanged }
                try Task.checkCancellation()
                let output: AgenTTYDictationOutput
                if let dictation {
                    output = try await AgenTTYRealtimeDictation.transcribe(
                        dictation: dictation, recording: recording, backend: capture.backend,
                        languageHints: capture.plan.languages, customVocabulary: capture.plan.dictionary
                    )
                } else {
                    guard let recording else { throw SpeechKitError.invalidRequest("Dictation recording is unavailable") }
                    let context = capture.backend.promptFormat == .unsupported ? nil :
                        Self.normalizeDictationShellContext(await destination?.captureContext(maxLines: Self.dictationShellContextLineCount))
                    let instructions = Self.dictationInstructions(for: capture.backend, shellContext: context)
                    let engine = try await AgenTTYBatchTranscription.engine(for: capture.backend.model)
                    let audio = try await recording.transcriptionAudio(maximumByteCount: engine.maximumAudioByteCount)
                    let request = TranscriptionRequest(
                        audio: audio, languageHints: capture.plan.languages,
                        customVocabulary: capture.plan.dictionary, instructions: instructions
                    )
                    let text = try await engine.transcribe(request).text
                    output = AgenTTYDictationOutput(
                        text: text, model: capture.backend.libraryIdentifier,
                        kind: instructions == nil ? .providerOutput : .contextualOutput,
                        contextWasUsed: context != nil
                    )
                }
                await dictationLibrary.record(
                    capture, text: output.text, kind: output.kind, model: output.model,
                    contextWasUsed: output.contextWasUsed
                )
                guard !Task.isCancelled else { throw DictationLibraryError.accountChanged }
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, await destination?.insert(text) != true, !Task.isCancelled {
                    dictationAlert = .manualPaste(text)
                }
            } catch {
                await dictation?.cancel()
                await dictationLibrary.record(
                    capture, text: error is CancellationError ? "cancelled" : String(reflecting: type(of: error)),
                    kind: .failure, model: capture.backend.libraryIdentifier, contextWasUsed: false
                )
                if let incomplete = error as? IncompleteDictationRecording<String> { recording = incomplete.recording }
                if AgenTTYDictationErrorPresentation.shouldCaptureToSentry(error) {
                    AgenTTYSentryService.capture(error: error, context: "dictation_transcription_failure", data: ["backend_identifier": capture.backend.logIdentifier])
                }
                if case SpeechKitError.relayRejected(kind: "unauthorized") = error {
                    await AgenTTYDictationRelayClient.shared.invalidateSession()
                }
                messages.append(AgenTTYDictationErrorPresentation.message(
                    for: error, hasLifetimeAccess: lifetimeAccessController?.hasLifetimeAccess == true, now: Date()
                ))
            }
            await originalSealed
            if !messages.isEmpty { dictationAlert = .failed(messages.joined(separator: "\n\n")) }
            if let recording { try? await session.store.discard(recording) }
        })
    }

    private var isDictationStopRequested: Bool {
        if case .arming(stopRequested: true) = dictationPhase { true } else { false }
    }

    private func armDictation(destination: TerminalBridge.DictationDestination?) async {
        let permissionWasDenied = audioSessionBoundary.recordPermission == .denied
        guard await ensureMicrophonePermission() else {
            dictationPhase = .idle
            if permissionWasDenied { dictationAlert = .microphoneAccessOff }
            return
        }
        guard !isDictationStopRequested else {
            dictationPhase = .idle
            return
        }
        var capture: AgenTTYDictationLibrary.Capture?
        var writer: DictationRecordingWriter<String>?
        var dictation: RealtimeDictation?
        do {
            let preparedCapture = try await dictationLibrary.prepare(backend: dictationBackend())
            capture = preparedCapture
            let accountEvents = preparedCapture.accountFence != nil
                ? await dictationLibrary.accountEvents(for: preparedCapture) : nil
            registerDictationAudioSessionObserversIfNeeded()
            let hapticsEnabled = try await audioSessionBoundary.activateForRecording()
            if !hapticsEnabled { EsmaLog.terminal.error("dictation recording-session haptics are not enabled") }
            let model = preparedCapture.backend.model
            if model.capture == .streaming {
                dictation = try await AgenTTYRealtimeDictation.make(
                    model: model, languageHints: preparedCapture.plan.languages,
                    customVocabulary: preparedCapture.plan.dictionary
                )
            }
            if case .relayMAITranscribe2 = preparedCapture.backend {
                await AgenTTYDictationRelayClient.shared.reportTierMismatch(hasLifetimeAccess: lifetimeAccessController?.hasLifetimeAccess == true)
            }
            let store: DictationRecordingStore<String>
            if let realtimeRecordingStore { store = realtimeRecordingStore }
            else {
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "Dictation")
                store = DictationRecordingStore(directory: directory, retention: try DictationRecordingRetention(maximumCount: 2, maximumAge: .seconds(24 * 60 * 60)))
                realtimeRecordingStore = store
            }
            let providerWriter = try await store.startRecording(owner: preparedCapture.backend.libraryIdentifier, sampleRate: dictation?.sampleRate ?? 16_000)
            writer = providerWriter
            let audioCapture = makeAudioCapture(dictation?.sampleRate ?? 16_000)
            let providerSession = dictation
            let originalWriter = preparedCapture.writer
            guard !isDictationStopRequested else { throw CancellationError() }
            try originalWriter?.configure(format: audioCapture.inputFormat)
            try audioCapture.start(originalAudioInput: { buffer in originalWriter?.append(buffer) }) { data in
                providerWriter.append(data)
                providerSession?.append(data)
            }
            var accountMonitor: Task<Void, Never>?
            if let accountEvents, let accountFence = preparedCapture.accountFence {
                accountMonitor = Task { @MainActor [weak self] in
                    var fence = accountFence
                    for await session in accountEvents {
                        guard !Task.isCancelled else { break }
                        if !fence.admits(session) {
                            self?.endDictationForAccountChange()
                            break
                        }
                    }
                }
            }
            dictationPhase = .recording(
                DictationSession(
                    audioCapture: audioCapture,
                    dictation: dictation,
                    writer: providerWriter,
                    store: store,
                    capture: preparedCapture,
                    destination: destination,
                    accountMonitor: accountMonitor
                ),
                pause: nil
            )
        } catch {
            await dictation?.cancel()
            if let capture {
                await dictationLibrary.finishOriginal(capture)
                await dictationLibrary.record(capture, text: error is CancellationError ? "cancelled" : String(reflecting: type(of: error)), kind: .failure, model: capture.backend.libraryIdentifier, contextWasUsed: false)
            }
            if let writer { try? await writer.discard() }
            if !(error is CancellationError) {
                dictationAlert = .failed(AgenTTYDictationErrorPresentation.message(
                    for: error, hasLifetimeAccess: lifetimeAccessController?.hasLifetimeAccess == true, now: Date()
                ))
            }
            deactivateAudioSession()
            dictationPhase = .idle
        }
    }

    private func endDictationForAccountChange() {
        if case .processing(let task) = dictationPhase {
            task.cancel()
        } else {
            finishDictation(.accountChanged)
        }
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch audioSessionBoundary.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                audioSessionBoundary.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    private func deactivateAudioSession() {
        do {
            try audioSessionBoundary.deactivateAfterRecording()
        } catch {
            EsmaLog.terminal.error("dictation failed to deactivate audio session: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func registerDictationAudioSessionObserversIfNeeded() {
        if dictationInterruptionObserver != nil { return }

        let notificationCenter = NotificationCenter.default
        dictationInterruptionObserver = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: audioSessionBoundary.notificationObject,
            queue: .main
        ) { [weak self] notification in
            let payload = DictationInterruptionPayload(notification: notification)
            MainActor.assumeIsolated { [weak self, payload] in
                self?.handleDictationAudioInterruption(payload)
            }
        }

        dictationRouteChangeObserver = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSessionBoundary.notificationObject,
            queue: .main
        ) { [weak self] notification in
            let payload = DictationRouteChangePayload(notification: notification)
            MainActor.assumeIsolated { [weak self, payload] in
                self?.handleDictationAudioRouteChange(payload)
            }
        }
    }

    private func handleDictationAudioInterruption(_ payload: DictationInterruptionPayload?) {
        guard let payload else {
            EsmaLog.terminal.error("dictation interruption payload missing required fields")
            return
        }

        switch payload.type {
        case .began:
            pauseDictation(for: .interruption)
        case .ended:
            guard payload.options.contains(.shouldResume) else {
                EsmaLog.terminal.notice("dictation interruption ended without shouldResume; transcribing what was recorded")
                finishDictation(.completed)
                return
            }

            resumeDictation()
        @unknown default:
            break
        }
    }

    private func handleDictationAudioRouteChange(_ payload: DictationRouteChangePayload?) {
        guard let payload else {
            EsmaLog.terminal.error("dictation route-change payload missing required fields")
            return
        }

        switch payload.reason {
        case .oldDeviceUnavailable, .noSuitableRouteForCategory:
            pauseDictation(for: .routeLoss)
        default:
            break
        }

        if case .recording(_, pause: .some(.routeLoss)) = dictationPhase, audioSessionBoundary.isInputAvailable {
            resumeDictation()
        }
    }

    private func pauseDictation(for cause: DictationPause) {
        guard case .recording(let session, pause: .none) = dictationPhase else { return }
        session.audioCapture.pause()
        dictationPhase = .recording(session, pause: cause)
        EsmaLog.terminal.notice("dictation paused cause=\(String(describing: cause), privacy: .public)")
    }

    private func resumeDictation() {
        guard case .recording(let session, pause: .some(let cause)) = dictationPhase else { return }
        do {
            try audioSessionBoundary.activateForResume()
            try session.audioCapture.resume()
            dictationPhase = .recording(session, pause: nil)
            EsmaLog.terminal.notice("dictation resumed cause=\(String(describing: cause), privacy: .public)")
        } catch {
            EsmaLog.terminal.error("dictation resume failed; transcribing what was recorded: \(error.localizedDescription, privacy: .public)")
            finishDictation(.completed)
        }
    }
}

private nonisolated struct DictationInterruptionPayload: Sendable {
    let type: AVAudioSession.InterruptionType
    let options: AVAudioSession.InterruptionOptions

    nonisolated init?(notification: Notification) {
        guard let userInfo = notification.userInfo else { return nil }
        guard let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt else {
            return nil
        }
        guard let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return nil
        }

        self.type = type
        if let rawOptions = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
            options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
        } else {
            options = []
        }
    }
}

private nonisolated struct DictationRouteChangePayload: Sendable {
    let reason: AVAudioSession.RouteChangeReason

    nonisolated init?(notification: Notification) {
        guard let userInfo = notification.userInfo else { return nil }
        guard let rawReason = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt else {
            return nil
        }
        guard let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
            return nil
        }
        self.reason = reason
    }
}
