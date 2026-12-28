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

    @Test @MainActor
    func droppedFlowIsDeadOnceItRetransmitsOverAReachablePath() async {
        let result = await deadPath(reachable: true) { tick in
            .init(unacknowledgedBytes: 90, retransmittedBytes: UInt64(tick / 6))
        }
        #expect(result.isDead)
        #expect(result.ticks == 9)
    }

    @Test @MainActor
    func busyHostUnreachableNetworkAndRecoveredFlowStayConnected() async {
        let busy = await deadPath(reachable: true) { tick in
            .init(unacknowledgedBytes: tick % 3 == 0 ? 0 : 90, retransmittedBytes: UInt64(tick))
        }
        let offline = await deadPath(reachable: false) { tick in
            .init(unacknowledgedBytes: 90, retransmittedBytes: UInt64(tick))
        }
        let waitingToRetransmit = await deadPath(reachable: true) { _ in
            .init(unacknowledgedBytes: 90, retransmittedBytes: 4)
        }
        let recovered = await deadPath(reachable: true) { tick in
            .init(unacknowledgedBytes: tick < 8 ? 90 : 0, retransmittedBytes: UInt64(tick))
        }
        #expect(!busy.isDead)
        #expect(!offline.isDead)
        #expect(!waitingToRetransmit.isDead)
        #expect(!recovered.isDead)
    }

    @MainActor
    private func deadPath(
        reachable: Bool,
        sample: (Int) -> SSHDeadPathCheck.Sample
    ) async -> (isDead: Bool, ticks: Int) {
        var ticks = 0
        let isDead = await SSHDeadPathCheck.waitUntilDead(
            receivedData: { ticks >= 40 },
            sample: { sample(ticks) },
            connectTime: { reachable ? .milliseconds(20) : nil },
            pause: { ticks += 1 }
        )
        return (isDead, ticks)
    }

    @Test(arguments: [
        (AgenTTYConnectionLifecycleEvent.willResignActive, state(live: true), AgenTTYConnectionLifecycleAction.beginBackgroundWarmHold),
        (.didEnterBackground, state(live: true), .beginBackgroundWarmHold),
        (.didEnterBackground, state(pending: true), .beginBackgroundWarmHold),
        (.didEnterBackground, state(), .none),
        (.didBecomeActive, state(), .reconnectActiveHost),
        (.didBecomeActive, state(live: true), .verifyTransportLiveness),
        (.didBecomeActive, state(target: false), .none),
        (.didBecomeActive, state(recovery: true), .none),
    ])
    func lifecycle(event: AgenTTYConnectionLifecycleEvent, state: AgenTTYConnectionLifecycleState, expected: AgenTTYConnectionLifecycleAction) {
        #expect(AgenTTYConnectionLifecyclePolicy.action(for: event, state: state) == expected)
    }

    private static func state(target: Bool = true, live: Bool = false, pending: Bool = false, recovery: Bool = false) -> AgenTTYConnectionLifecycleState {
        .init(
            hasActiveConnectionTarget: target,
            hasLiveTransport: live,
            hasPendingConnectionWork: pending,
            hasRecoveryRequest: recovery,
            isShuttingDown: false
        )
    }
}
