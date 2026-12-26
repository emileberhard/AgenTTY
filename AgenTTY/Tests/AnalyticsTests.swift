import Foundation
import Testing
@testable import AgenTTY_iOS

@Suite
final class AnalyticsTests: Sendable {
    private let outboxDirectoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    deinit {
        try? FileManager.default.removeItem(at: outboxDirectoryURL)
    }

    private func events(in body: Data) throws -> [[String: Any]] {
        let request = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try #require(request["events"] as? [[String: Any]])
    }

    @MainActor
    @Test
    func expiredTrialPreviewProducesBlockedAnalyticsAccessState() {
        let state = AgenTTYLifetimeAccessController.previewExpiredTrial().analyticsAccessState

        #expect(!state.hasLifetimeAccess)
        #expect(state.trialExpired)
        #expect(abs(state.trialRemainingUsageSeconds - 0) <= 0.000_000_1)
        #expect(abs(state.trialConsumedUsageSeconds - AgenTTYTrialPolicy.usageLimit) <= 0.000_000_1)
    }

    @Test
    func analyticsClientFlushEncodesDeviceContextAndRicherEvents() async throws {
        let transport = ClientTestTransport()
        let client = makeAnalyticsClient(transport: transport)

        await client.recordHostSetupFlow(
            AgenTTYAnalyticsHostSetupFlowEvent(
                flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                    id: nil,
                    method: .automatic,
                    stage: .saveSucceeded,
                    isEdit: false,
                    usesTailscaleAddress: true
                ),
                savedHostCount: 1,
                hostID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
            )
        )
        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )
        await client.recordSSHSessionCompleted(
            AgenTTYAnalyticsSSHSessionCompletedEvent(
                sessionID: "ssh-session-1",
                hostID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
                duration: 45,
                wasReady: true,
                disconnectCategory: .shellClosed,
                disconnectReason: nil,
                failureStage: nil,
                hadTerminalInput: true,
                inputEventCount: 3,
                authMode: .key,
                hostKeyHash: nil
            )
        )
        await client.flushPendingEvents()

        #expect(transport.ensureDeviceIdentityCallCount == 1)
        #expect(transport.requests.count == 1)

        let requestBody = try #require(transport.requestBodies.first)
        let requestJSON = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])

        #expect(requestJSON["device_id"] as? String == "11111111-2222-3333-4444-555555555555")
        #expect(requestJSON["device_secret"] as? String == "device-secret")

        let deviceContext = try #require(requestJSON["device_context"] as? [String: Any])
        #expect(deviceContext["system_version"] as? String == "26.2")
        #expect(deviceContext["device_model_identifier"] as? String == "iPhone17,3")
        #expect(deviceContext["device_family"] as? String == "phone")
        #expect(deviceContext["locale_identifier"] as? String == "en_SE")
        #expect(deviceContext["preferred_languages"] as? [String] == ["en-SE", "sv-SE"])

        let events = try #require(requestJSON["events"] as? [[String: Any]])
        #expect(events.count == 3)
        #expect(events.allSatisfy { $0["payload_version"] as? Int == 2 })

        let payloadObjects = events.compactMap { $0["payload"] as? [String: Any] }
        #expect(payloadObjects.count == 3)
        #expect(payloadObjects.contains(where: { payload in
            let flow = payload["flow"] as? [String: Any]
            return flow?["stage"] as? String == "save_succeeded"
        }))
        #expect(payloadObjects.contains(where: { $0["stage"] as? String == "shown" }))
        #expect(payloadObjects.contains(where: { payload in
                let disconnect = payload["disconnect"] as? [String: Any]
                let input = payload["input"] as? [String: Any]
                return disconnect?["category"] as? String == "shell_closed"
                    && input?["event_count"] as? Int == 3
            }))
    }

    @Test
    func activeSessionSendsSetupDiagnosticsBeforeClosing() async throws {
        let transport = ClientTestTransport()
        let client = makeAnalyticsClient(transport: transport)
        let access = Self.blockedAnalyticsAccessState
        await client.setSceneActive(true, accessState: access, savedHostCount: 0, activeHostPresent: false)

        await client.recordHostSetupFlow(AgenTTYAnalyticsHostSetupFlowEvent(
            flow: .init(id: "flow-1", method: .automatic, stage: .failed, isEdit: false, usesTailscaleAddress: false),
            detectedUsername: .init(value: "developer", source: .whoamiCommand, suspicious: true),
            edits: .init(host: true, port: false, username: true),
            candidates: .init(
                selected: .init(value: "agentty.local", kind: .localDomain, source: .hostname, rank: 1),
                allValues: ["agentty.local"], count: 1, highConfidenceCount: 0, allLowConfidence: true
            ),
            hostEnvironment: .init(platform: .linux, flags: [.wsl]),
            reachability: .init(attemptCount: 2, failureSubtype: .dns),
            error: .init(category: .reachability, message: nil)
        ))
        let activeRequests = transport.requestBodies
        await client.setSceneActive(false, accessState: access, savedHostCount: 0, activeHostPresent: false)

        let setup = try #require(try activeRequests.flatMap(events).first { $0["event_type"] as? String == "host_setup_flow_event" })
        let payload = try #require(setup["payload"] as? [String: Any])
        let context = try #require(payload["context"] as? [String: Any])
        let completed = try #require(try transport.requestBodies.flatMap(events).first { $0["event_type"] as? String == "app_session_completed" })
        let completion = try #require(completed["payload"] as? [String: Any])
        let session = try #require(completion["session"] as? [String: Any])
        let sessionID = try #require(session["id"] as? String)
        #expect(context["app_session_id"] as? String == sessionID)
        #expect((payload["flow"] as? [String: Any])?["id"] as? String == "flow-1")
        #expect((payload["detected_username"] as? [String: Any])?["source"] as? String == "whoami_command")
        #expect(payload["edits"] as? [String: Bool] == ["host": true, "port": false, "username": true])
        let candidates = try #require(payload["candidates"] as? [String: Any])
        let selected = try #require(candidates["selected"] as? [String: Any])
        #expect(selected["source"] as? String == "hostname")
        #expect(selected["kind"] as? String == "local_domain")
        #expect(candidates["count"] as? Int == 1)
        #expect(candidates["all_low_confidence"] as? Bool == true)
        let host = try #require(payload["host_environment"] as? [String: Any])
        #expect(host["platform"] as? String == "linux")
        #expect(host["flags"] as? [String] == ["wsl"])
        let reachability = try #require(payload["reachability"] as? [String: Any])
        #expect(reachability["attempt_count"] as? Int == 2)
        #expect(reachability["failure_subtype"] as? String == "dns")
        #expect((payload["error"] as? [String: Any])?["category"] as? String == "reachability")
    }

    @Test
    func verificationFailureIncludesTheFailedStageAndDisconnectCause() async throws {
        let transport = ClientTestTransport()
        let client = makeAnalyticsClient(transport: transport)
        await client.recordHostSetupFlow(AgenTTYAnalyticsHostSetupFlowEvent(
            flow: .init(id: "flow-1", method: .automatic, stage: .verificationFailed, isEdit: false, usesTailscaleAddress: false),
            verification: .init(attemptCount: 2, failureStage: .sshAuth, disconnectCategory: .authFailed),
            error: .init(category: .connectionVerification, message: nil)
        ))
        await client.flushPendingEvents()

        let event = try #require(try transport.requestBodies.flatMap(events).first)
        let payload = try #require(event["payload"] as? [String: Any])
        #expect((payload["flow"] as? [String: Any])?["stage"] as? String == "verification_failed")
        #expect((payload["error"] as? [String: Any])?["category"] as? String == "connection_verification")
        let verification = try #require(payload["verification"] as? [String: Any])
        #expect(verification["attempt_count"] as? Int == 2)
        #expect(verification["failure_stage"] as? String == "ssh_auth")
        #expect(verification["disconnect_category"] as? String == "auth_failed")
    }

    @MainActor
    @Test
    func automaticReviewDraftDescribesItsCandidatesAndEdits() throws {
        var draft = HostFormDraft(defaultKeyID: nil, setupMethod: .automaticReview)
        draft.pairingHostCandidates = [
            AgenTTYResolvedPairingHostCandidate(
                value: "studio.tail1234.ts.net",
                kind: .tailscaleFQDN,
                source: .tailscaleMagicDNS,
                rank: 1
            ),
            AgenTTYResolvedPairingHostCandidate(value: "studio.local", kind: .localDomain, source: .hostname, rank: 2),
        ]
        draft.setAutomaticConnectionValues(address: "studio.tail1234.ts.net", port: 22, username: "emil")
        draft.address = "Studio.local"
        draft.portText = "2222"

        let event = AgenTTYAnalyticsHostSetupFlowEvent(
            stage: .saveTapped,
            flowID: "flow-1",
            draft: draft,
            isEdit: false
        )

        #expect(event.flow.method == .automatic)
        #expect(event.detectedUsername?.value == "emil")
        #expect(event.edits == AgenTTYAnalyticsHostSetupEditsPayload(host: true, port: true, username: false))
        let candidates = try #require(event.candidates)
        #expect(candidates.selected?.kind == .localDomain)
        #expect(candidates.selected?.rank == 2)
        #expect(candidates.count == 2)
        #expect(candidates.highConfidenceCount == 1)
        #expect(candidates.allLowConfidence == false)
    }

    @Test
    func analyticsClientAppSessionCompletedIncludesSessionCounters() async throws {
        let transport = ClientTestTransport()
        let dateBox = AnalyticsClientDateBox(Date(timeIntervalSince1970: 1_715_000_000))
        let client = makeAnalyticsClient(
            transport: transport,
            nowProvider: { dateBox.current }
        )

        await client.setSceneActive(
            true,
            accessState: Self.blockedAnalyticsAccessState,
            savedHostCount: 0,
            activeHostPresent: false
        )
        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )
        await client.recordSSHSessionCompleted(
            AgenTTYAnalyticsSSHSessionCompletedEvent(
                sessionID: "ssh-session-2",
                hostID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
                duration: 30,
                wasReady: true,
                disconnectCategory: .shellClosed,
                disconnectReason: nil,
                failureStage: nil,
                hadTerminalInput: true,
                inputEventCount: 5,
                authMode: .key,
                hostKeyHash: nil
            )
        )

        dateBox.current = dateBox.current.addingTimeInterval(90)

        await client.setSceneActive(
            false,
            accessState: Self.blockedAnalyticsAccessState,
            savedHostCount: 2,
            activeHostPresent: true
        )

        let sent = try transport.requestBodies.flatMap(events)
        let appSessionEvent = try #require(sent.first { $0["event_type"] as? String == "app_session_completed" })
        let payload = try #require(appSessionEvent["payload"] as? [String: Any])
        let session = try #require(payload["session"] as? [String: Any])

        #expect(session["saved_host_count"] as? Int == 2)
        #expect(session["active_host_present"] as? Bool == true)
        #expect(session["had_paywall_visible"] as? Bool == true)
        #expect(session["ssh_session_count"] as? Int == 1)
        #expect(session["ready_ssh_session_count"] as? Int == 1)
        #expect(session["had_terminal_input"] as? Bool == true)
        #expect(session["duration_seconds"] as? Int == 90)
    }

    @Test
    func analyticsClientFlushLoadsLegacyOutboxEventsWithoutPayloadVersion() async throws {
        let transport = ClientTestTransport()
        let writerClient = makeAnalyticsClient(transport: transport)
        await writerClient.recordHostSetupFlow(
            AgenTTYAnalyticsHostSetupFlowEvent(
                flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                    id: nil,
                    method: .manual,
                    stage: .saveSucceeded,
                    isEdit: false,
                    usesTailscaleAddress: false
                ),
                savedHostCount: 1
            )
        )

        let outboxFileURL = outboxDirectoryURL.appendingPathComponent("analytics-outbox.v1.json")
        var persistedOutbox = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: outboxFileURL)) as? [[String: Any]])
        try #require(persistedOutbox.count == 1)
        persistedOutbox[0]["payload_version"] = nil
        let legacyOutboxData = try JSONSerialization.data(withJSONObject: persistedOutbox)
        try legacyOutboxData.write(to: outboxFileURL, options: .atomic)

        let client = makeAnalyticsClient(
            transport: transport,
            nowProvider: { Date(timeIntervalSince1970: 1_715_000_100) }
        )

        await client.flushPendingEvents()

        #expect(transport.requests.count == 1)
        let requestBody = try #require(transport.requestBodies.first)
        let requestJSON = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        let events = try #require(requestJSON["events"] as? [[String: Any]])
        let event = try #require(events.first)
        let payload = try #require(event["payload"] as? [String: Any])

        #expect(event["payload_version"] == nil)
        #expect((payload["flow"] as? [String: Any])?["method"] as? String == "manual")
        #expect((payload["flow"] as? [String: Any])?["stage"] as? String == "save_succeeded")
        #expect((payload["host"] as? [String: Any])?["saved_host_count"] as? Int == 1)
    }

    @Test
    func analyticsClientConcurrentFlushesCoalesce() async throws {
        let transport = ClientTestTransport()
        let client = makeAnalyticsClient(transport: transport)

        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await client.flushPendingEvents()
                }
            }
        }

        #expect(transport.ensureDeviceIdentityCallCount == 1)
        #expect(transport.requests.count == 1)
    }

    @Test
    func analyticsClientQuarantinesSingleValidationRejectedEventAndFlushesLaterEvents() async throws {
        let transport = ClientTestTransport { request, body, _ in
            let url = try #require(request.url)
            let requestBody = try #require(body)
            let requestJSON = try #require(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
            let events = try #require(requestJSON["events"] as? [[String: Any]])
            let rejectedEvent = events.first { $0["event_type"] as? String == "host_setup_flow_event" }

            if let rejectedEvent {
                return try makeJSONResponse(
                    url: url,
                    statusCode: 400,
                    body: [
                        "detail": "Analytics host-setup payload is invalid.",
                        "event_id": rejectedEvent["event_id"] as? String ?? "unknown",
                        "event_type": "host_setup_flow_event",
                        "field": "verification",
                        "rule": "failure_requires_stage_and_disconnect_category",
                    ]
                )
            }

            return (
                try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)),
                Data()
            )
        }
        let client = makeAnalyticsClient(transport: transport)

        await client.recordHostSetupFlow(
            AgenTTYAnalyticsHostSetupFlowEvent(
                flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                    id: "flow-rejected",
                    method: .automatic,
                    stage: .verificationFailed,
                    isEdit: false,
                    usesTailscaleAddress: false
                ),
                error: AgenTTYAnalyticsHostSetupErrorPayload(category: .connectionVerification, message: nil)
            )
        )
        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )

        await client.flushPendingEvents()

        let batches = try transport.requestBodies.map(events)
        let accepted = batches.filter { !$0.contains { $0["event_type"] as? String == "host_setup_flow_event" } }
        #expect(accepted.flatMap { $0 }.compactMap { $0["event_type"] as? String } == ["paywall_event"])
        #expect(batches.first?.first?["event_type"] as? String == "host_setup_flow_event")
        await client.flushPendingEvents()
        #expect(transport.requests.count == batches.count)
    }

    @Test
    func analyticsClientRetryableFailureKeepsEventInOutbox() async throws {
        let transport = ClientTestTransport { request, _, transport in
            let url = try #require(request.url)
            if transport.requests.count == 1 {
                return try makeJSONResponse(
                    url: url,
                    statusCode: 500,
                    body: ["detail": "temporary failure"]
                )
            }

            return (
                try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)),
                Data()
            )
        }
        let client = makeAnalyticsClient(transport: transport)

        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )

        await client.flushPendingEvents()
        await client.flushPendingEvents()

        #expect(transport.requests.count == 2)
        let sent = try transport.requestBodies.flatMap(events)
        try #require(sent.count == 2)
        let originalID = try #require(sent[0]["event_id"] as? String)
        #expect(sent[1]["event_id"] as? String == originalID)
    }

    @Test
    func analyticsClientPersistsPartialFlushBeforeRetryableFailure() async throws {
        let transport = ClientTestTransport { request, body, _ in
            let url = try #require(request.url)
            let requestBody = try #require(body)
            let requestJSON = try #require(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
            let events = try #require(requestJSON["events"] as? [[String: Any]])
            let eventTypes = events.compactMap { $0["event_type"] as? String }

            if let rejectedEvent = events.first(where: { $0["event_type"] as? String == "host_setup_flow_event" }) {
                return try makeJSONResponse(
                    url: url,
                    statusCode: 400,
                    body: [
                        "detail": "Analytics host-setup payload is invalid.",
                        "event_id": rejectedEvent["event_id"] as? String ?? "unknown",
                        "event_type": "host_setup_flow_event",
                        "field": "verification",
                        "rule": "failure_requires_stage_and_disconnect_category",
                    ]
                )
            }

            if eventTypes == ["key_material_event"] {
                return try makeJSONResponse(
                    url: url,
                    statusCode: 500,
                    body: ["detail": "temporary failure"]
                )
            }

            return (
                try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)),
                Data()
            )
        }
        let client = makeAnalyticsClient(transport: transport)

        await client.recordPaywall(
            AgenTTYAnalyticsPaywallEvent(stage: .shown, accessState: Self.blockedAnalyticsAccessState)
        )
        await client.recordHostSetupFlow(
            AgenTTYAnalyticsHostSetupFlowEvent(
                flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                    id: "flow-rejected",
                    method: .automatic,
                    stage: .verificationFailed,
                    isEdit: false,
                    usesTailscaleAddress: false
                ),
                error: AgenTTYAnalyticsHostSetupErrorPayload(category: .connectionVerification, message: nil)
            )
        )
        await client.recordKeyMaterial(
            AgenTTYAnalyticsKeyMaterialEvent(
                operation: .generate,
                stage: .succeeded,
                keyType: .ed25519,
                failureReason: nil,
                failureDetail: nil
            )
        )

        await client.flushPendingEvents()
        let batches = try transport.requestBodies.map(events)
        let accepted = batches.filter { $0.allSatisfy { $0["event_type"] as? String == "paywall_event" } }
        #expect(accepted.flatMap { $0 }.count == 1)
        let failed = try #require(batches.last)
        try #require(failed.count == 1)
        #expect(failed[0]["event_type"] as? String == "key_material_event")
        let failedID = try #require(failed[0]["event_id"] as? String)

        let retry = ClientTestTransport()
        let reopened = makeAnalyticsClient(transport: retry)
        await reopened.flushPendingEvents()
        await reopened.flushPendingEvents()
        let retried = try retry.requestBodies.flatMap(events)
        try #require(retried.count == 1)
        #expect(retried[0]["event_id"] as? String == failedID)
        #expect(retried[0]["event_type"] as? String == "key_material_event")
    }

    private func makeAnalyticsClient(
        transport: ClientTestTransport,
        nowProvider: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_715_000_000) }
    ) -> AgenTTYAnalyticsClient {
        let identity = AgenTTYAnalyticsResolvedIdentity(
            appTransactionID: "app-transaction-id",
            originalPurchaseDateEpochSeconds: 1_715_000_000,
            bundleID: "com.example.agentty.tests",
            appTransactionEnvironment: .production
        )
        let session = makeRequestHandlerURLSession(handler: transport.handle)

        return AgenTTYAnalyticsClient(
            flavor: .main,
            urlSession: session,
            fileManager: .default,
            bundle: .main,
            appVersionOverride: "1.0.7",
            buildNumberOverride: "2",
            outboxDirectoryURL: outboxDirectoryURL,
            identityResolver: { _, _ in identity },
            deviceIdentityProvider: {
                AgenTTYNotificationDeviceIdentity(
                    deviceID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                    deviceSecret: "device-secret"
                )
            },
            deviceIdentityEnsurer: { _, _ in
                transport.incrementEnsureDeviceIdentityCallCount()
            },
            deviceContextProvider: {
                AgenTTYAnalyticsDeviceContext(
                    systemVersion: "26.2",
                    deviceModelIdentifier: "iPhone17,3",
                    deviceFamily: .phone,
                    localeIdentifier: "en_SE",
                    preferredLanguages: ["en-SE", "sv-SE"]
                )
            },
            dateProvider: nowProvider
        )
    }

    private static var blockedAnalyticsAccessState: AgenTTYAnalyticsAccessState {
        AgenTTYAnalyticsAccessState(
            hasFinishedInitialAccessLoad: true,
            hasLifetimeAccess: false,
            trialExpired: true,
            trialConsumedUsageSeconds: AgenTTYTrialPolicy.usageLimit,
            trialRemainingUsageSeconds: 0,
            interactiveContentAllowed: false,
            gateBlocking: true
        )
    }
}
