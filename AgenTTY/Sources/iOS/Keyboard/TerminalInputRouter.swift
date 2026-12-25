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
    func insertDictationText(_ text: String, fallbackBytes: [UInt8])
    func insertClipboardText(_ text: String, fallbackBytes: [UInt8])
    func insertClipboardImages(_ imagePayloads: [TerminalClipboardImagePayload], fallbackBytes: [UInt8])
    func insertClipboardFiles(_ fileProviders: [any TerminalClipboardItemProvider], fallbackBytes: [UInt8])
    func captureDictationShellContext(maxLines: Int) async -> String?
    func setDirectionalPadCursorStyle(active: Bool)
    func dismissConnectionRecovery()
    func retryActiveConnection()
    func retryNotificationSetup()
}

extension TerminalInputSink {
    func applyClipboardPastePayload(_ payload: TerminalClipboardPastePayload?, fallbackBytes: [UInt8]) {
        switch payload {
        case .images(let imagePayloads) where !imagePayloads.isEmpty:
            insertClipboardImages(imagePayloads, fallbackBytes: fallbackBytes)

        case .files(let fileProviders) where !fileProviders.isEmpty:
            insertClipboardFiles(fileProviders, fallbackBytes: fallbackBytes)

        case .text(let text) where !text.isEmpty:
            insertClipboardText(text, fallbackBytes: fallbackBytes)

        default:
            sendTerminalBytes(fallbackBytes)
        }
    }
}

enum AgenTTYDictationAlert: Equatable {
    case microphoneAccessOff
    case failed(String)

    var title: String {
        switch self {
        case .microphoneAccessOff: "Microphone Access Off"
        case .failed: "Dictation Error"
        }
    }

    var message: String {
        switch self {
        case .microphoneAccessOff: "Allow microphone access in Settings to use dictation."
        case .failed(let message): message
        }
    }
}

@MainActor
@Observable
final class TerminalInputRouter {
    private(set) var isDictationRecording = false
    private(set) var isDictationProcessing = false
    private(set) var isDictationArming = false
    var dictationAlert: AgenTTYDictationAlert?
    var lifetimeAccessController: AgenTTYLifetimeAccessController?
    var keyboardEncodingMode: KeyboardEncodingMode = .defaultShortcuts
    var hostConnectionPhase: AgenTTYHostConnectionPhase = .disconnected
    var hostConnectionMethod: AgenTTYHostConnectionMethod?
    private(set) var connectionRecoveryRequest: AgenTTYConnectionRecoveryRequest?
    var notificationIssue: AgenTTYNotificationIssue?

    var isDictationCaptureActive: Bool {
        isDictationArming || isDictationRecording
    }

    var isDictationButtonActive: Bool {
        isDictationCaptureActive || isDictationProcessing
    }

    @ObservationIgnored
    private weak var sink: (any TerminalInputSink)?
    @ObservationIgnored
    private var realtimeAudioCapture: (any DictationAudioCapture)?
    @ObservationIgnored
    private var realtimeDictation: RealtimeDictation?
    @ObservationIgnored
    private var realtimeRecordingWriter: DictationRecordingWriter<String>?
    @ObservationIgnored
    private var realtimeRecordingStore: DictationRecordingStore<String>?
    @ObservationIgnored
    private var activeDictationCapture: AgenTTYDictationLibrary.Capture?
    @ObservationIgnored
    private var libraryAccountMonitor: Task<Void, Never>?
    @ObservationIgnored
    private var dictationProcessingTask: Task<Void, Never>?
    @ObservationIgnored
    private var dictationGeneration = UUID()
    @ObservationIgnored
    private var dictationInterruptionObserver: NSObjectProtocol?
    @ObservationIgnored
    private var dictationRouteChangeObserver: NSObjectProtocol?
    @ObservationIgnored
    private var shouldMaintainDictationRecording = false
    @ObservationIgnored
    private var pausedForDictationRouteLoss = false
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
    @ObservationIgnored
    private let clipboardPayloadProvider: @MainActor () async -> TerminalClipboardPastePayload?

    init(
        audioSessionBoundary: any DictationAudioSessionBoundary = SystemDictationAudioSessionBoundary(),
        dictationLibrary: AgenTTYDictationLibrary = .shared,
        dictationBackend: @escaping @MainActor () throws -> AgenTTYDictation.Backend = AgenTTYDictation.currentBackend,
        makeAudioCapture: @escaping @MainActor (_ sampleRate: Int) -> any DictationAudioCapture = AgenTTYRealtimeAudioCapture.init(sampleRate:),
        clipboardPayloadProvider: @escaping @MainActor () async -> TerminalClipboardPastePayload? = TerminalClipboard.generalPastePayload
    ) {
        self.audioSessionBoundary = audioSessionBoundary
        self.dictationLibrary = dictationLibrary
        self.dictationBackend = dictationBackend
        self.makeAudioCapture = makeAudioCapture
        self.clipboardPayloadProvider = clipboardPayloadProvider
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
        if keyboardState.shouldHandleModifierAction(action) {
            guard let modifier = action.modifierKey else {
                preconditionFailure("modifier action expected a concrete modifier key")
            }
            keyboardState.handleModifierTap(modifier)
            return
        }

        keyboardState.markHeldModifierUsage()
        let activeModifiers = keyboardState.activeChordModifiers

        switch action {
        case .character(let char):
            let payload = characterBytes(for: char, keyboardState: keyboardState, modifiers: activeModifiers)
            if shouldHandleClipboardPaste(for: char, modifiers: activeModifiers) {
                let fallbackBytes = payload
                resolveAndHandleClipboardPaste(fallbackBytes: fallbackBytes)
                keyboardState.consumeOneShotModifiers(activeModifiers)
                return
            }
            sendBytes(payload)
            keyboardState.consumeOneShotModifiers(activeModifiers)

        case .backspace, .enter, .space, .tab, .escape, .arrowUp, .arrowDown, .arrowRight, .arrowLeft:
            if let payload = nonCharacterBytes(for: action, modifiers: activeModifiers) {
                sendBytes(payload)
            }
            keyboardState.consumeOneShotModifiers(activeModifiers)

        case .shift, .ctrl, .alt:
            // Handled by modifier state logic before the switch; kept for exhaustiveness.
            break

        case .directionPad:
            // Directional pad emits concrete arrow actions and should not route directly.
            break

        case .symbolLayer:
            keyboardState.toggleSymbols()
            keyboardState.consumeOneShotModifiers(activeModifiers)

        case .dictation:
            keyboardState.consumeOneShotModifiers(activeModifiers)
            handleDictationTap()
        }
    }

    /// Routes a single hardware-keyboard event (iPad Magic Keyboard etc.) into the
    /// existing terminal byte encoder. Bypasses `KeyboardState` entirely: the
    /// slide-chord, one-shot and shift-state machinery is virtual-keyboard-specific,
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
            handleDictationTap()

        case .shift, .ctrl, .alt, .symbolLayer, .directionPad:
            // Modifier-only and virtual-keyboard-only actions never originate
            // from hardware key events on this path.
            break
        }
    }

    // MARK: - Private

    private func characterBytes(for char: String, keyboardState: KeyboardState, modifiers: Set<ModifierKey>) -> [UInt8] {
        TerminalParityKeyEncoder.encodeCharacter(char, isUppercase: keyboardState.isUppercase, modifiers: modifiers)
    }

    private func nonCharacterBytes(for action: KeyAction, modifiers: Set<ModifierKey>) -> [UInt8]? {
        if keyboardEncodingMode == .defaultShortcuts,
           let shortcutBytes = customShortcutBytes(for: action, modifiers: modifiers) {
            return shortcutBytes
        }
        return TerminalParityKeyEncoder.encodeNonCharacter(action: action, modifiers: modifiers)
    }

    private func customShortcutBytes(for action: KeyAction, modifiers: Set<ModifierKey>) -> [UInt8]? {
        let hasShift = modifiers.contains(.shift)
        let hasAlt = modifiers.contains(.alt)
        let hasCtrl = modifiers.contains(.ctrl)

        // Option+Left/Right mirrors Mac terminal word navigation.
        if hasAlt, !hasCtrl, !hasShift {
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
        if hasCtrl, !hasAlt, !hasShift {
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

    private func utf8Bytes(for text: String) -> [UInt8] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        return Array(normalized.utf8)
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

    private func resolveAndHandleClipboardPaste(fallbackBytes: [UInt8]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let payload = await clipboardPayloadProvider()
            handleClipboardPastePayload(payload, fallbackBytes: fallbackBytes)
        }
    }

    private func handleClipboardPastePayload(
        _ payload: TerminalClipboardPastePayload?,
        fallbackBytes: [UInt8]
    ) {
        guard let sink else {
            sendBytes(fallbackBytes)
            return
        }
        sink.applyClipboardPastePayload(payload, fallbackBytes: fallbackBytes)
    }

    private func handleDictationTap() {
        guard Self.isDictationAIEnabled else {
            let message = Self.dictationDisabledMessage
            EsmaLog.terminal.notice("dictation blocked: \(message, privacy: .public)")
            dictationAlert = .failed(message)
            return
        }

        if isDictationProcessing || isDictationArming {
            return
        }

        if isDictationRecording {
            beginStoppingDictation(.completed)
        } else {
            beginArmingDictation()
        }
    }

    private func beginArmingDictation() {
        isDictationArming = true
        Task(priority: .userInitiated) { @MainActor [weak self] in
            await self?.startDictation()
        }
    }

    private enum DictationCaptureEnd {
        case completed
        case failed(any Error)
    }

    private func beginStoppingDictation(_ ending: DictationCaptureEnd) {
        guard let audioCapture = realtimeAudioCapture,
              let writer = realtimeRecordingWriter,
              let capture = activeDictationCapture,
              let store = realtimeRecordingStore else { return }
        let dictation = realtimeDictation
        let generation = dictationGeneration
        shouldMaintainDictationRecording = false
        pausedForDictationRouteLoss = false
        isDictationArming = false
        isDictationRecording = false
        isDictationProcessing = true
        realtimeAudioCapture = nil
        realtimeDictation = nil
        realtimeRecordingWriter = nil
        activeDictationCapture = nil
        audioCapture.stop()
        deactivateAudioSession()

        dictationProcessingTask = Task(priority: .userInitiated) { @MainActor [self] in
            async let originalSealed: Void = dictationLibrary.finishOriginal(capture)
            var recording: DictationRecording<String>?
            var messages: [String] = []
            defer {
                isDictationProcessing = false
                dictationProcessingTask = nil
                libraryAccountMonitor?.cancel()
                libraryAccountMonitor = nil
            }
            do {
                do { recording = try await writer.finish() }
                catch {
                    if let incomplete = error as? IncompleteDictationRecording<String> { recording = incomplete.recording }
                    else if dictation == nil { throw error }
                }
                if case .failed(let error) = ending { throw error }
                try Task.checkCancellation()
                let output: AgenTTYDictationOutput
                if let dictation {
                    output = try await AgenTTYRealtimeDictation.transcribe(
                        dictation: dictation, recording: recording, backend: capture.backend,
                        languageHints: capture.plan.languages, customVocabulary: capture.plan.dictionary
                    )
                } else {
                    guard let recording else { throw SpeechKitError.invalidRequest("Dictation recording is unavailable") }
                    let context = capture.backend.promptFormat == .unsupported ? nil : await captureDictationShellContext()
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
                guard generation == dictationGeneration else { throw DictationLibraryError.accountChanged }
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let fallbackBytes = utf8Bytes(for: text)
                    if let sink { sink.insertDictationText(text, fallbackBytes: fallbackBytes) }
                    else { sendBytes(fallbackBytes) }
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
            if let recording { try? await store.discard(recording) }
        }
    }

    private func startDictation() async {
        let permissionWasDenied = audioSessionBoundary.recordPermission == .denied
        guard await ensureMicrophonePermission() else {
            isDictationArming = false
            if permissionWasDenied { dictationAlert = .microphoneAccessOff }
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
            try originalWriter?.configure(format: audioCapture.inputFormat)
            try audioCapture.start(originalAudioInput: { buffer in originalWriter?.append(buffer) }) { data in
                providerWriter.append(data)
                providerSession?.append(data)
            }
            realtimeAudioCapture = audioCapture
            realtimeDictation = dictation
            realtimeRecordingWriter = providerWriter
            activeDictationCapture = preparedCapture
            if let accountEvents, let accountFence = preparedCapture.accountFence {
                libraryAccountMonitor = Task { @MainActor [weak self] in
                    var fence = accountFence
                    for await session in accountEvents {
                        guard !Task.isCancelled else { break }
                        if !fence.admits(session) {
                            guard let self else { break }
                            dictationGeneration = UUID()
                            if isDictationProcessing { dictationProcessingTask?.cancel() }
                            else { beginStoppingDictation(.failed(DictationLibraryError.accountChanged)) }
                            break
                        }
                    }
                }
            }
            shouldMaintainDictationRecording = true
            pausedForDictationRouteLoss = false
            isDictationRecording = true
        } catch {
            await dictation?.cancel()
            if let capture {
                await dictationLibrary.finishOriginal(capture)
                await dictationLibrary.record(capture, text: String(reflecting: type(of: error)), kind: .failure, model: capture.backend.libraryIdentifier, contextWasUsed: false)
            }
            if let writer { try? await writer.discard() }
            dictationAlert = .failed(AgenTTYDictationErrorPresentation.message(
                for: error, hasLifetimeAccess: lifetimeAccessController?.hasLifetimeAccess == true, now: Date()
            ))
            deactivateAudioSession()
        }
        isDictationArming = false
    }

    private func captureDictationShellContext() async -> String? {
        guard let sink else { return nil }
        let rawContext = await sink.captureDictationShellContext(maxLines: Self.dictationShellContextLineCount)
        let normalizedContext = Self.normalizeDictationShellContext(rawContext)
        guard let normalizedContext else {
            EsmaLog.terminal.debug("dictation context capture unavailable")
            return nil
        }
        let lineCount = normalizedContext.split(whereSeparator: \.isNewline).count
        EsmaLog.terminal.debug(
            "dictation context captured lines=\(lineCount) chars=\(normalizedContext.count)"
        )
        return normalizedContext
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
            guard shouldMaintainDictationRecording else { return }
            pauseDictationRecordingIfNeeded(context: "audio-session interruption")
        case .ended:
            guard shouldMaintainDictationRecording else { return }
            guard payload.options.contains(.shouldResume) else {
                EsmaLog.terminal.notice("dictation interruption ended without shouldResume; transcribing what was recorded")
                beginStoppingDictation(.completed)
                return
            }

            resumeDictationRecordingIfNeeded(context: "interruption")
        @unknown default:
            break
        }
    }

    private func handleDictationAudioRouteChange(_ payload: DictationRouteChangePayload?) {
        guard shouldMaintainDictationRecording else { return }
        guard let payload else {
            EsmaLog.terminal.error("dictation route-change payload missing required fields")
            return
        }

        switch payload.reason {
        case .oldDeviceUnavailable, .noSuitableRouteForCategory:
            if pauseDictationRecordingIfNeeded(context: "route change") {
                pausedForDictationRouteLoss = true
                EsmaLog.terminal.notice(
                    "dictation route became unavailable: \(payload.reason.rawValue, privacy: .public)"
                )
            }
        default:
            break
        }

        if pausedForDictationRouteLoss, audioSessionBoundary.isInputAvailable {
            resumeDictationRecordingIfNeeded(context: "route change")
        }
    }

    @discardableResult
    private func pauseDictationRecordingIfNeeded(context: String) -> Bool {
        if let realtimeAudioCapture, realtimeAudioCapture.isRecording {
            realtimeAudioCapture.pause()
            EsmaLog.terminal.notice("dictation paused due to \(context, privacy: .public)")
            return true
        }
        return false
    }

    private func resumeDictationRecordingIfNeeded(context: String) {
        guard shouldMaintainDictationRecording else { return }
        if realtimeAudioCapture?.isRecording == true {
            pausedForDictationRouteLoss = false
            return
        }

        do {
            try audioSessionBoundary.activateForResume()
            if let realtimeAudioCapture {
                try realtimeAudioCapture.resume()
            } else {
                return
            }

            guard realtimeAudioCapture?.isRecording == true else {
                throw DictationRecordingError.failedToResume
            }

            pausedForDictationRouteLoss = false
            isDictationRecording = true
            EsmaLog.terminal.notice("dictation resumed after \(context, privacy: .public)")
        } catch {
            shouldMaintainDictationRecording = false
            pausedForDictationRouteLoss = false
            isDictationRecording = false
            EsmaLog.terminal.error("dictation resume failed after \(context, privacy: .public): \(error.localizedDescription, privacy: .public)")
            beginStoppingDictation(.failed(error))
        }
    }

    private enum DictationRecordingError: LocalizedError {
        case failedToResume

        var errorDescription: String? {
            switch self {
            case .failedToResume:
                "failed to resume dictation recorder"
            }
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
