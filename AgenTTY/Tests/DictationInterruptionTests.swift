import AVFoundation
import DictationLibrary
import Foundation
import Testing
@testable import AgenTTY_iOS

@MainActor
@Suite(.serialized)
struct DictationInterruptionTests {
    @Test(.timeLimit(.minutes(1)))
    func transcribesWhatWasSaidWhenRecordingMayNotResume() async throws {
        let dictation = try await startDictation()

        postInterruption(.began)
        #expect(!dictation.capture.isRecording)
        #expect(dictation.router.isDictationRecording)

        postInterruption(.ended)
        #expect(dictation.capture.isStopped)
        #expect(dictation.router.isDictationProcessing)
        #expect(!dictation.router.isDictationRecording)
    }

    @Test(.timeLimit(.minutes(1)))
    func keepsRecordingWhenRecordingMayResume() async throws {
        let dictation = try await startDictation()

        postInterruption(.began)
        postInterruption(.ended, options: .shouldResume)
        #expect(dictation.capture.isRecording)
        #expect(dictation.router.isDictationRecording)
        #expect(!dictation.router.isDictationProcessing)
    }

    private func startDictation() async throws -> (router: TerminalInputRouter, capture: FakeAudioCapture) {
        let store = AgenTTYSharedDefaults.store
        let previousModel = store.string(forKey: AgenTTYDictation.modelStorageKey)
        store.set(AgenTTYDictation.Model.elevenLabsScribeV2.rawValue, forKey: AgenTTYDictation.modelStorageKey)
        defer { store.set(previousModel, forKey: AgenTTYDictation.modelStorageKey) }

        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let capture = try FakeAudioCapture(onStart: { startedContinuation.yield() })
        let router = TerminalInputRouter(
            audioSessionBoundary: FakeAudioSessionBoundary(),
            dictationLibrary: AgenTTYDictationLibrary(background: NoBackgroundExecution()) {
                throw DictationLibraryError.invalidConfiguration
            },
            makeAudioCapture: { _ in capture }
        )
        router.handleHardwareKey(action: .dictation, modifiers: [])
        for await _ in started { break }
        try #require(router.isDictationRecording)
        return (router, capture)
    }

    private func postInterruption(
        _ type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions = []
    ) {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: type.rawValue,
                AVAudioSessionInterruptionOptionKey: options.rawValue,
            ]
        )
    }
}

private struct FakeAudioSessionBoundary: DictationAudioSessionBoundary {
    var notificationObject: AVAudioSession { AVAudioSession.sharedInstance() }
    var recordPermission: AVAudioApplication.recordPermission { .granted }
    var isInputAvailable: Bool { true }
    func requestRecordPermission(_ callback: @Sendable @escaping (Bool) -> Void) { callback(true) }
    func activateForRecording() async throws -> Bool { true }
    func activateForResume() throws {}
    func deactivateAfterRecording() throws {}
}

private final class NoBackgroundExecution: DictationBackgroundExecution {
    func hold(named name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {}
    func release() {}
}

@MainActor
private final class FakeAudioCapture: DictationAudioCapture {
    let inputFormat: AVAudioFormat
    private(set) var isRecording = false
    private(set) var isStopped = false
    private let onStart: () -> Void

    init(onStart: @escaping () -> Void) throws {
        inputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        self.onStart = onStart
    }

    func start(
        originalAudioInput: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        audioInput: @escaping @Sendable (Data) -> Void
    ) throws {
        isRecording = true
        onStart()
    }

    func pause() { isRecording = false }
    func resume() throws { isRecording = true }

    func stop() {
        isRecording = false
        isStopped = true
    }
}
