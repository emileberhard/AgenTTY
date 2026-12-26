import Foundation
import Synchronization

nonisolated final class AgenTTYSSHOneShotSession<Output: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Output, any Error>?
        var session: SSHClientSession?
        var isFinished = false
    }

    private let state = Mutex(State())

    var session: SSHClientSession? {
        state.withLock { $0.session }
    }

    @MainActor
    func run(_ makeSession: () -> SSHClientSession) async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = state.withLock { state in
                    guard !state.isFinished else { return true }
                    state.continuation = continuation
                    return false
                }
                guard !isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let session = makeSession()
                let isFinished = state.withLock { state in
                    guard !state.isFinished else { return true }
                    state.session = session
                    return false
                }
                if isFinished {
                    session.close()
                } else {
                    session.connect()
                }
            }
        } onCancel: {
            finish(with: .failure(CancellationError()))
        }
    }

    func finish(with result: Result<Output, any Error>) {
        let finished = state.withLock { state in
            defer { state = State(isFinished: true) }
            return state
        }
        finished.session?.close()
        finished.continuation?.resume(with: result)
    }
}
