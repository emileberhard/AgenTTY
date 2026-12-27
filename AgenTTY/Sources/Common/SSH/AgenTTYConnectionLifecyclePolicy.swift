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
