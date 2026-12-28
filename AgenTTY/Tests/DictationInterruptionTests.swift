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

    @Test(.timeLimit(.minutes(1)))
    func stoppingWhileTheMicrophoneOpensNeverRecords() async throws {
        let capture = try FakeAudioCapture(onStart: {})
        let router = makeRouter(capture: capture)

        router.startDictation()
        router.stopDictation()
        while router.isDictationButtonActive { await Task.yield() }

        #expect(!capture.isRecording)
        #expect(!capture.isStopped)
        #expect(router.dictationAlert == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: UInt64(1)...40)
    func stoppingAlwaysClosesTheMicrophone(seed: UInt64) async throws {
        let capture = try FakeAudioCapture(onStart: {})
        let router = makeRouter(capture: capture)
        var state = seed

        for _ in 0..<12 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            switch (state >> 33) % 6 {
            case 0: router.startDictation()
            case 1: router.stopDictation()
            case 2: postInterruption(.began)
            case 3: postInterruption(.ended, options: .shouldResume)
            case 4: postInterruption(.ended)
            default: for _ in 0..<50 { await Task.yield() }
            }
        }
        router.stopDictation()
        while router.isDictationCaptureActive { await Task.yield() }

        #expect(!capture.isRecording)
    }

    private func startDictation() async throws -> (router: TerminalInputRouter, capture: FakeAudioCapture) {
        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let capture = try FakeAudioCapture(onStart: { startedContinuation.yield() })
        let router = makeRouter(capture: capture)
        router.handleHardwareKey(action: .dictation, modifiers: [])
        for await _ in started { break }
        try #require(router.isDictationRecording)
        return (router, capture)
    }

    private func makeRouter(capture: FakeAudioCapture) -> TerminalInputRouter {
        TerminalInputRouter(
            audioSessionBoundary: FakeAudioSessionBoundary(),
            dictationLibrary: AgenTTYDictationLibrary(background: NoBackgroundExecution()) {
                throw DictationLibraryError.invalidConfiguration
            },
            dictationBackend: { .direct(.elevenLabsScribeV2) },
            makeAudioCapture: { _ in capture }
        )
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
