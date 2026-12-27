import Foundation
import Testing
@testable import AgenTTY_iOS

@Suite
struct TerminalConnectionLifecycleTests {
    @Test @MainActor
    func inboundTrafficSkipsOrStopsProbes() async {
        var attempts = 0
        let resumed = await SSHLivenessCheck.run(receivedData: { true }, probe: {
            attempts += 1
            return false
        })
        #expect(resumed?.outcome == .inbound)
        #expect(attempts == 0)

        let recovered = await SSHLivenessCheck.run(receivedData: { attempts > 0 }, probe: {
            attempts += 1
            return false
        })
        #expect(recovered?.outcome == .inbound)
        #expect(attempts == 1)
    }

    @Test(arguments: [true, false]) @MainActor
    func oneFailedProbeNeedsConfirmation(secondSucceeds: Bool) async {
        var attempts = 0
        let result = await SSHLivenessCheck.run(receivedData: { false }, probe: {
            attempts += 1
            return attempts == 2 && secondSucceeds
        })
        #expect(result?.outcome == (secondSucceeds ? .confirmed : .failed))
        #expect(attempts == 2)
    }

    @Test
    func willResignActiveBeginsWarmHoldWhenLiveTransportExists() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: true,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .willResignActive, state: state) == .beginBackgroundWarmHold)
    }

    @Test
    func backgroundBeginsWarmHoldWhenLiveTransportExists() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: true,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didEnterBackground, state: state) == .beginBackgroundWarmHold)
    }

    @Test
    func backgroundBeginsWarmHoldWhenReconnectWorkIsPending() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: false,
            hasPendingConnectionWork: true,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didEnterBackground, state: state) == .beginBackgroundWarmHold)
    }

    @Test
    func backgroundDoesNothingWhenNoConnectionWorkExists() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: false,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didEnterBackground, state: state) == .none)
    }

    @Test
    func foregroundReconnectsActiveHostWhenNothingIsRunning() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: false,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didBecomeActive, state: state) == .reconnectActiveHost)
    }

    @Test
    func foregroundVerifiesLivenessWhenTransportLooksAlive() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: true,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didBecomeActive, state: state) == .verifyTransportLiveness)
    }

    @Test
    func foregroundDoesNotReconnectWithoutActiveHost() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: false,
            hasLiveTransport: false,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: false,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didBecomeActive, state: state) == .none)
    }

    @Test
    func foregroundDoesNotReconnectWhenRecoveryIsAlreadyRequired() {
        let state = AgenTTYConnectionLifecycleState(
            hasActiveConnectionTarget: true,
            hasLiveTransport: false,
            hasPendingConnectionWork: false,
            hasRecoveryRequest: true,
            isShuttingDown: false
        )

        #expect(AgenTTYConnectionLifecyclePolicy.action(for: .didBecomeActive, state: state) == .none)
    }
}
