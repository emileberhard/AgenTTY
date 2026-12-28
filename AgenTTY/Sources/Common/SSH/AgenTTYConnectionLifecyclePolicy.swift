import Foundation

nonisolated enum AgenTTYConnectionLifecycleEvent: Sendable {
    case willResignActive
    case didEnterBackground
    case didBecomeActive
}

nonisolated enum AgenTTYConnectionLifecycleAction: Sendable, Equatable {
    case none
    case beginBackgroundWarmHold
    case reconnectActiveHost
    /// Transport looks alive but may have died silently while the app was
    /// inactive (network switch during background). Probe it instead of
    /// trusting the socket.
    case verifyTransportLiveness
}

nonisolated struct AgenTTYConnectionLifecycleState: Sendable, Equatable {
    let hasActiveConnectionTarget: Bool
    let hasLiveTransport: Bool
    let hasPendingConnectionWork: Bool
    let hasRecoveryRequest: Bool
    let isShuttingDown: Bool
}

nonisolated enum AgenTTYConnectionLifecyclePolicy {
    static func action(
        for event: AgenTTYConnectionLifecycleEvent,
        state: AgenTTYConnectionLifecycleState
    ) -> AgenTTYConnectionLifecycleAction {
        guard !state.isShuttingDown else {
            return .none
        }

        switch event {
        case .willResignActive, .didEnterBackground:
            if state.hasLiveTransport || state.hasPendingConnectionWork {
                return .beginBackgroundWarmHold
            }
            return .none

        case .didBecomeActive:
            guard state.hasActiveConnectionTarget else {
                return .none
            }
            guard !state.hasLiveTransport else {
                return .verifyTransportLiveness
            }
            guard !state.hasPendingConnectionWork else {
                return .none
            }
            guard !state.hasRecoveryRequest else {
                return .none
            }
            return .reconnectActiveHost
        }
    }
}

enum SSHLivenessTrigger: String {
    case foreground
    case path
    case swipe
    case select
    case create
    case poll
}

struct SSHLivenessCheck: Equatable {
    enum Outcome: String {
        case inbound
        case confirmed
        case failed
    }

    let outcome: Outcome
    let attempts: Int

    @MainActor
    static func run(
        receivedData: () -> Bool,
        probe: () async -> Bool
    ) async -> Self? {
        var attempts = 0
        while !Task.isCancelled {
            if receivedData() {
                return Self(outcome: .inbound, attempts: attempts)
            }
            guard attempts < 2 else {
                return Self(outcome: .failed, attempts: attempts)
            }
            attempts += 1
            if await probe() {
                return Self(outcome: .confirmed, attempts: attempts)
            }
        }
        return nil
    }
}

/// Proves that a direct connection was abandoned by the network: the host's
/// kernel acknowledges nothing, although it accepts a new connection and at
/// least one retransmission was sent after it did. A host that is merely busy
/// still acknowledges, so it never counts as dead.
enum SSHDeadPathCheck {
    nonisolated struct Sample: Sendable {
        let unacknowledgedBytes: UInt32
        let retransmittedBytes: UInt64
    }

    static let interval = Duration.milliseconds(250)
    private static let minimumSilentSamples = 4

    @MainActor
    static func waitUntilDead(
        receivedData: () -> Bool,
        sample: () async -> Sample?,
        connectTime: () async -> Duration?,
        pause: () async throws -> Void = { try await Task.sleep(for: interval) }
    ) async -> Bool {
        var unacknowledgedBytes: UInt32 = 0
        var silentSamples = 0
        var retransmittedBytesWhenReachable: UInt64?
        var requiredSilentSamples = minimumSilentSamples

        while !receivedData() {
            guard (try? await pause()) != nil, let current = await sample() else { return false }
            let isSilent = current.unacknowledgedBytes > 0 && current.unacknowledgedBytes >= unacknowledgedBytes
            unacknowledgedBytes = current.unacknowledgedBytes
            guard isSilent else {
                silentSamples = 0
                retransmittedBytesWhenReachable = nil
                continue
            }

            if let retransmittedBytesWhenReachable {
                guard current.retransmittedBytes > retransmittedBytesWhenReachable else { continue }
                silentSamples += 1
                if silentSamples >= requiredSilentSamples {
                    return !receivedData()
                }
                continue
            }

            silentSamples += 1
            guard silentSamples >= minimumSilentSamples else { continue }
            silentSamples = 0
            guard let connectTime = await connectTime() else { continue }
            guard let reachable = await sample() else { return false }
            retransmittedBytesWhenReachable = reachable.retransmittedBytes
            requiredSilentSamples = max(minimumSilentSamples, Int((connectTime * 2 / interval).rounded(.up)))
        }
        return false
    }
}
