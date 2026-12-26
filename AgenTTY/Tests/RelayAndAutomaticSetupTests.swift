import Foundation
import Testing
@testable import AgenTTY_iOS

@Suite
struct RelayAndAutomaticSetupTests {
    @Test
    func automaticSetupModeRecommendedCommand() {
        #expect(AgenTTYAutomaticSetupMode.recommended.badge != nil)
        #expect(AgenTTYAutomaticSetupMode.recommended.command == "npx -y @agentty-app/pair")
    }

    @Test
    func automaticSetupModeDirectOnlyCommand() {
        #expect(AgenTTYAutomaticSetupMode.directOnly.badge == nil)
        #expect(AgenTTYAutomaticSetupMode.directOnly.command == "npx -y @agentty-app/pair --direct-only")
    }

    @Test
    func pendingClaimSurvivesUntilTheTenMinuteDeadline() throws {
        let suite = "PendingClaim-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keyID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        AgenTTYAutomaticSetupPendingStateStore.saveClaiming(
            pairingCode: "ABCD-EFGH", keyID: keyID, flowID: "flow", now: now, userDefaults: defaults
        )

        let saved = AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now.addingTimeInterval(599))
        #expect(saved == .claiming(AgenTTYAutomaticSetupPendingClaim(
            pairingCode: "ABCD-EFGH", keyID: keyID, flowID: "flow", startedAtEpochSeconds: 1_000, expiresAtEpochSeconds: 1_600
        )))
        #expect(AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now.addingTimeInterval(600)) == nil)
        #expect(AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now) == nil)
    }

    @Test
    func claimedSessionIsRemovedAtTheServerDeadline() throws {
        let suite = "ClaimedSession-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keyID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        AgenTTYAutomaticSetupPendingStateStore.saveClaimed(
            sessionID: "session", keyID: keyID, flowID: "flow", claimedAtEpochSeconds: 1_000,
            expiresAtEpochSeconds: 1_030, userDefaults: defaults
        )

        let saved = AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now.addingTimeInterval(29))
        #expect(saved == .claimed(AgenTTYAutomaticSetupPendingSession(
            sessionID: "session", keyID: keyID, flowID: "flow", claimedAtEpochSeconds: 1_000, expiresAtEpochSeconds: 1_030
        )))
        #expect(AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now.addingTimeInterval(30)) == nil)
        #expect(AgenTTYAutomaticSetupPendingStateStore.load(userDefaults: defaults, date: now) == nil)
    }

    @MainActor
    @Test
    func pairingRelayClientRetriesUnauthorizedClaimAfterEnsuringIdentity() async throws {
        let baseURL = URL(string: "https://agentty.esmadil.se")!
        let identity = AgenTTYNotificationDeviceIdentity(
            deviceID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            deviceSecret: "device-secret"
        )
        let transport = ClientTestTransport { request, _, transport in
            let url = try #require(request.url)
            switch url.path {
            case "/v1/pairing-sessions/claim":
                if transport.requests.count == 1 {
                    return try makeJSONResponse(
                        url: url,
                        statusCode: 401,
                        body: ["error": "unauthorized"]
                    )
                }
                #expect(transport.ensureDeviceIdentityCallCount == 1)
                return try makeJSONResponse(
                    url: url,
                    statusCode: 200,
                    body: [
                        "session_id": "session-1",
                        "expires_at_epoch_seconds": 123,
                    ]
                )
            default:
                throw NSError(domain: "ClientTestTransport", code: 1)
            }
        }
        let client = AgenTTYPairingRelayClient(
            urlSession: makeRequestHandlerURLSession(handler: transport.handle),
            baseURLProvider: { baseURL },
            deviceIdentityProvider: { identity },
            deviceIdentityEnsurer: { _, _, _ in
                transport.incrementEnsureDeviceIdentityCallCount()
            }
        )

        let claim = try await client.claimPairingSession(
            code: "ABCD-EFGH",
            publicKey: "ssh-ed25519 AAAATEST test"
        )

        #expect(claim.sessionID == "session-1")
        #expect(claim.expiresAtEpochSeconds == 123)
        #expect(transport.requests.count == 2)
        #expect(transport.ensureDeviceIdentityCallCount == 1)

        let bodies = try transport.requestBodies.map { try #require(JSONSerialization.jsonObject(with: $0) as? NSDictionary) }
        try #require(bodies.count == 2)
        #expect(bodies[0]["code"] as? String == "ABCD-EFGH")
        #expect(bodies[0]["public_key"] as? String == "ssh-ed25519 AAAATEST test")
        #expect(bodies[1] == bodies[0])
    }

    @MainActor
    @Test
    func sshRelayClientRetriesUnauthorizedAfterEnsuringIdentity() async throws {
        let baseURL = URL(string: "https://agentty.esmadil.se")!
        let identity = AgenTTYNotificationDeviceIdentity(
            deviceID: UUID(uuidString: "88888888-2222-3333-4444-555555555555")!,
            deviceSecret: "relay-device-secret-2"
        )
        let transport = ClientTestTransport { request, _, transport in
            let url = try #require(request.url)
            if transport.requests.count == 1 {
                return try makeJSONResponse(
                    url: url,
                    statusCode: 401,
                    body: ["error": "unauthorized"]
                )
            }
            return try makeJSONResponse(
                url: url,
                statusCode: 200,
                body: [
                    "relay_session_id": "relay-session-2",
                    "expires_at_epoch_seconds": 456,
                    "authorization_token": "relay-token-2",
                    "websocket_url": "wss://agentty.esmadil.se/v1/ssh-relay-sessions/relay-session-2/ws",
                ]
            )
        }
        let client = AgenTTYSSHRelayClient(
            urlSession: makeRequestHandlerURLSession(handler: transport.handle),
            baseURLProvider: { baseURL },
            deviceIdentityProvider: { identity },
            deviceIdentityEnsurer: { _, _ in
                transport.incrementEnsureDeviceIdentityCallCount()
            }
        )

        let session = try await client.issueRelaySession(relayHostID: "relay-host-2")

        #expect(session.relaySessionID == "relay-session-2")
        #expect(transport.requests.count == 2)
        #expect(transport.ensureDeviceIdentityCallCount == 1)
    }

    @MainActor
    @Test
    func sshRelayClientMapsUncodedForbiddenToRelayConnectorOffline() async throws {
        let client = AgenTTYSSHRelayClient(
            urlSession: makeRequestHandlerURLSession { request in
                let url = try #require(request.url)
                return try makeJSONResponse(
                    url: url,
                    statusCode: 403,
                    body: ["error": "connector offline"]
                )
            }
        )

        let error = try await #require(throws: AgenTTYSSHRelayError.self) {
            try await client.issueRelaySession(relayHostID: "relay-host-3")
        }
        guard case .relayConnectorOffline = error else {
            Issue.record("Expected relayConnectorOffline, got \(error)")
            return
        }
    }
    @MainActor
    @Test
    func sshRelayClientSurfacesTypedResourceLimitWithoutIdentityRepair() async throws {
        let client = AgenTTYSSHRelayClient(
            urlSession: makeRequestHandlerURLSession { request in
                #expect(request.value(forHTTPHeaderField: "x-agentty-resource-errors") == "1")
                return try makeJSONResponse(url: #require(request.url), statusCode: 429, body: ["code": "relay_bandwidth", "detail": "Relay data allowance reached."])
            },
            deviceIdentityEnsurer: { _, _ in Issue.record("A resource limit must not repair device identity") }
        )
        let error = try await #require(throws: AgenTTYSSHRelayError.self) {
            try await client.issueRelaySession(relayHostID: "relay-host")
        }
        guard case .resourceLimit(let detail) = error else {
            Issue.record("Expected resource limit, got \(error)")
            return
        }
        #expect(detail == "Relay data allowance reached.")
    }

}
