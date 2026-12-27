import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Testing
import Synchronization
@testable import AgenTTY_iOS

final class SSHFailureSurfacingTests {
    private let hostID = UUID()
    private let defaultsSuiteName = "SSHFailureSurfacingTests-\(UUID().uuidString)"

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
    }

    @Test
    func rejectedKeyReportsAuthenticationFailure() async throws {
        let server = try await LoopbackSSHServer.start(hostKey: NIOSSHPrivateKey(ed25519Key: .init()))
        let clock = ContinuousClock()
        let startedAt = clock.now
        let probe = SessionProbe()
        let outcome = try await connect(to: server, trustedHostKeyStore: makeTrustedHostKeyStore(), probe: probe) { ssh in
            _ = try await ssh.runCommand("uname -s && uname -m").get()
        }
        let elapsed = clock.now - startedAt
        try await server.shutdown()

        #expect(probe.provisionCount == 0)
        #expect(probe.progress == [.signingIn])
        #expect(elapsed < .seconds(10))
        #expect(outcome.category == .authFailed)
        #expect(outcome.failureStage == .sshAuth)
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).message.contains("authorized_keys"))
    }

    @Test
    func changedHostKeyReportsHostKeyMismatch() async throws {
        let server = try await LoopbackSSHServer.start(hostKey: NIOSSHPrivateKey(ed25519Key: .init()))
        let store = makeTrustedHostKeyStore()
        try store.storePinnedHostKeys(
            hostID: hostID,
            address: "127.0.0.1",
            port: server.port,
            openSSHPublicKeys: [String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)]
        )
        let probe = SessionProbe()
        let outcome = try await connect(to: server, trustedHostKeyStore: store, probe: probe) { _ in }
        try await server.shutdown()

        #expect(probe.provisionCount == 0)
        #expect(outcome.category == .hostKeyMismatch)
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).suggestions.contains { $0.subtitle.contains("fingerprint") })
    }

    @Test
    func pairingAndSavedHostMustBothRecognizeThePresentedKey() throws {
        let store = makeTrustedHostKeyStore()
        let saved = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
        let paired = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
        try store.validateAndStore(hostID: hostID, address: "host", port: 22, hostKey: saved)

        try store.validateAndStore(
            hostID: hostID, address: "host", port: 22, hostKey: saved,
            acceptedOpenSSHPublicKeys: [String(openSSHPublicKey: saved)], storesValidatedKey: false
        )
        for key in [saved, paired] {
            #expect(throws: AgenTTYTrustedHostKeyValidationError.self) {
                try store.validateAndStore(
                    hostID: hostID, address: "host", port: 22, hostKey: key,
                    acceptedOpenSSHPublicKeys: [String(openSSHPublicKey: paired)], storesValidatedKey: false
                )
            }
        }
    }

    @Test
    func hostPreparationStartsOnlyAfterAuthenticationAndKeepsItsCause() async throws {
        let server = try await LoopbackSSHServer.start(
            hostKey: NIOSSHPrivateKey(ed25519Key: .init()),
            acceptsAuthentication: true,
            execStatus: { _ in nil }
        )
        let probe = SessionProbe()
        let outcome = try await connect(to: server, trustedHostKeyStore: makeTrustedHostKeyStore(), probe: probe) { _ in
            throw SSHCommandFailure.timedOut
        }
        try await server.shutdown()

        #expect(probe.provisionCount == 1)
        #expect(probe.progress == [.signingIn, .preparingHost])
        #expect(outcome.category == .hostSetupTimeout)
        #expect(outcome.failureStage == .preShellRuntime)
        #expect(!outcome.shouldReconnect)
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).suggestions.contains { $0.title.contains("shell") })
    }

    @Test
    func closingAnExecChannelWithoutAReplyIsAChannelFailure() {
        #expect(ExecCommandChannelHandler().result == .failure(.channelFailed))
    }

    @Test(.timeLimit(.minutes(1)))
    func notificationProvisioningSucceedsWhenOnlyTheConfigWriteIsAllowed() async throws {
        let requests = Mutex<[Bool]>([])
        let server = try await LoopbackSSHServer.start(
            hostKey: NIOSSHPrivateKey(ed25519Key: .init()),
            acceptsAuthentication: true,
            execStatus: { command in
                let writesConfig = command.contains("$HOME/.agentty/config/notify.json")
                requests.withLock { $0.append(writesConfig) }
                return writesConfig ? 0 : 1
            }
        )
        _ = try await connect(to: server, trustedHostKeyStore: makeTrustedHostKeyStore(), probe: SessionProbe()) { ssh in
            await #expect(throws: Never.self) {
                try await AgenTTYNotificationHostProvisioner.provision(
                    ssh: ssh,
                    relaySession: .init(relayToken: "test", expiresAtEpochSeconds: 2_000_000_000)
                )
            }
            throw CancellationError()
        }
        try await server.shutdown()
        #expect(requests.withLock { $0 } == [true])
    }

    @Test(.timeLimit(.minutes(1)))
    func closeAnswersACommandTheHostNeverRepliesTo() async throws {
        let execRequests = AsyncStream<Void>.makeStream()
        let server = try await LoopbackSSHServer.start(
            hostKey: NIOSSHPrivateKey(ed25519Key: .init()),
            acceptsAuthentication: true,
            execStatus: { _ in
                execRequests.continuation.yield()
                return nil
            }
        )
        let results = AsyncStream<SSHCommandResult>.makeStream()
        _ = try await connect(to: server, trustedHostKeyStore: makeTrustedHostKeyStore(), probe: SessionProbe()) { ssh in
            async let result = ssh.runCommand("true", timeout: .seconds(600))
            var requests = execRequests.stream.makeAsyncIterator()
            _ = await requests.next()
            ssh.close()
            results.continuation.yield(await result)
            results.continuation.finish()
            throw CancellationError()
        }
        var iterator = results.stream.makeAsyncIterator()
        let result = try #require(await iterator.next())
        try await server.shutdown()

        #expect(result == .failure(.channelFailed))
    }

    @Test(arguments: [
        PreShellFailureCase(
            error: URLError(.timedOut),
            stage: .hostToolsDownload,
            remedy: "internet"
        ),
        PreShellFailureCase(
            error: AgenTTYHostRuntimeProvisionError.remoteWriteFailed("$HOME/.agentty/config/notify.json"),
            stage: .preShellRuntime,
            remedy: "write access"
        ),
    ])
    func preShellFailureGuidance(_ failure: PreShellFailureCase) {
        let outcome = SSHClientSession.preShellFailureOutcome(for: failure.error)

        #expect(outcome.failureStage == failure.stage)
        #expect(outcome.rawReason.contains(failure.error.localizedDescription))
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).suggestions.contains { $0.title.contains(failure.remedy) })
    }

    private func makeTrustedHostKeyStore() -> AgenTTYTrustedHostKeyStore {
        AgenTTYTrustedHostKeyStore(
            userDefaults: UserDefaults(suiteName: defaultsSuiteName)!,
            flavor: .dev
        )
    }

    private func connect(
        to server: LoopbackSSHServer,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
        probe: SessionProbe,
        provisioner: @escaping @Sendable (SSHClientSession) async throws -> Void
    ) async throws -> AgenTTYSSHTerminationOutcome {
        let target = AgenTTYConnectionTarget(
            hostID: hostID,
            authentication: .key(UUID()),
            host: "127.0.0.1",
            username: "agentty",
            port: server.port,
            connectHost: "127.0.0.1",
            connectPort: server.port
        )
        let outcomes = AsyncStream<AgenTTYSSHTerminationOutcome>.makeStream()
        let session = SSHClientSession(
            connectionTarget: target,
            userAuthentication: .privateKey(
                username: "agentty",
                privateKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
            ),
            trustedHostKeyStore: trustedHostKeyStore,
            preShellProvisioner: { ssh in
                probe.recordProvision()
                try await provisioner(ssh)
            },
            progressHandler: { probe.record($0) },
            outputHandler: { _ in },
            readyHandler: {},
            disconnectHandler: { outcome in
                outcomes.continuation.yield(outcome)
                outcomes.continuation.finish()
            }
        )
        session.connect()
        defer { session.close() }

        var iterator = outcomes.stream.makeAsyncIterator()
        return try #require(await iterator.next())
    }
}

struct ConnectionFailureMappingTests {
    @Test
    func authorizedKeyLineReplacesTheCommentWithTheKeyName() {
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample"
        #expect(AgenTTYAuthorizedKeyLine.make(publicKey: "\(key) old@laptop", keyName: "iPhone") == "\(key) AgenTTY: iPhone")
        #expect(AgenTTYAuthorizedKeyLine.make(publicKey: key, keyName: "AgenTTY iPad") == "\(key) AgenTTY iPad")
        #expect(AgenTTYAuthorizedKeyLine.make(publicKey: key, keyName: "agentty-work") == "\(key) agentty-work")
        #expect(AgenTTYAuthorizedKeyLine.make(publicKey: key, keyName: " \n\t ") == "\(key) AgenTTY")
        #expect(AgenTTYAuthorizedKeyLine.make(publicKey: key, keyName: "Work\nKey\u{1B}[31m") == "\(key) AgenTTY: Work Key [31m")
    }

    @Test
    func displayTextDropsControlCharactersAndIsBounded() {
        #expect(AgenTTYDisplayText.sanitized("\u{1B}[31mdenied\r\n\tnow\u{7F}", maximumLength: 100) == "[31mdenied now")
        #expect(AgenTTYDisplayText.sanitized("\u{202E}evil\u{202C} name", maximumLength: 100) == "evil name")
        #expect(AgenTTYDisplayText.sanitized(" \n ", maximumLength: 100).isEmpty)
        #expect(AgenTTYDisplayText.sanitized(String(repeating: "x", count: 50), maximumLength: 10) == String(repeating: "x", count: 10))
    }

    @Test
    func authorizedKeyCommentIsBounded() {
        let key = "ssh-ed25519 AAAAexample"
        let line = AgenTTYAuthorizedKeyLine.make(publicKey: key, keyName: String(repeating: "k", count: 500))
        #expect(line == "\(key) AgenTTY: " + String(repeating: "k", count: 71))
    }

    @Test
    func passwordBootstrapInstallsTheNamedLine() {
        let line = AgenTTYAuthorizedKeyLine.make(publicKey: "ssh-ed25519 AAAAexample", keyName: "Neha’s iPhone")
        let command = AgenTTYSSHAuthorizedKeysInstaller.installPublicKeyCommand(authorizedKeyLine: line)
        #expect(command.contains("public_key='ssh-ed25519 AAAAexample AgenTTY: Neha’s iPhone'"))
        #expect(command.contains("$2 == key_blob"))
    }

    @Test(arguments: [
        PreflightCase(AgenTTYSSHKeyMaterialError.keyMaterialNotFound, .keyUnavailable, reconnects: false, detail: "private key"),
        PreflightCase(AgenTTYSSHKeyStoreError.keyNotFound, .keyUnavailable, reconnects: false, detail: "private key"),
        PreflightCase(AgenTTYSSHPasswordStoreError.passwordNotFound, .passwordUnavailable, reconnects: false, detail: "password"),
        PreflightCase(AgenTTYHostReachabilityError.invalidPort(0), .other, reconnects: false, detail: "Edit Host"),
        PreflightCase(
            AgenTTYHostReachabilityError.timedOut(host: "mini", port: 22, timeoutSeconds: 3),
            .connectTimeout, reconnects: true, detail: "port"
        ),
        PreflightCase(
            AgenTTYHostReachabilityError.failed(host: "mini", port: 22, reason: "nodename", subtype: .dns),
            .dnsFailure, reconnects: true, detail: "host name"
        ),
        PreflightCase(
            AgenTTYHostReachabilityError.failed(host: "mini", port: 22, reason: "refused", subtype: .connectionRefused),
            .networkError, reconnects: true, detail: "port"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(
                directFailure: URLError(.timedOut),
                relayFailure: AgenTTYSSHRelayError.unauthorized(AgenTTYBackendError(status: 403, body: Data(#"{"code":"relay_not_allowed"}"#.utf8)))
            ),
            .relayRejected, reconnects: false, detail: "Automatic Setup"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(
                directFailure: URLError(.timedOut),
                relayFailure: AgenTTYSSHRelayError.verificationRequired(
                    AgenTTYBackendError(status: 403, body: Data(#"{"code":"verification_required"}"#.utf8))
                )
            ),
            .relayVerificationRequired, reconnects: false, detail: "App Store"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(directFailure: nil, relayFailure: AgenTTYSSHRelayError.resourceLimit("3 of 3 relay sessions in use")),
            .relayLimit(detail: "3 of 3 relay sessions in use"), reconnects: false, detail: "3 of 3"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(directFailure: URLError(.timedOut), relayFailure: AgenTTYSSHRelayError.relayConnectorOffline),
            .relayConnectorOffline, reconnects: true, detail: "offline"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(directFailure: URLError(.timedOut), relayFailure: URLError(.notConnectedToInternet)),
            .relayUnavailable, reconnects: true, detail: "again"
        ),
        PreflightCase(
            AgenTTYRelayFallbackFailure(directFailure: nil, relayFailure: AgenTTYSSHRelayError.websocketOpenTimedOut),
            .relayUnavailable, reconnects: true, detail: "again"
        ),
    ])
    func preflightFailuresBecomeOutcomes(_ failure: PreflightCase) {
        let outcome = SSHClientSession.preflightFailureOutcome(for: failure.error)

        #expect(outcome.category == failure.category)
        #expect(outcome.failureStage == .preflight)
        #expect(outcome.shouldReconnect == failure.reconnects)
        #expect(!outcome.wasReady)
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).message.localizedCaseInsensitiveContains(failure.detail))
    }

    @Test
    func relayFallbackKeepsTheDirectFailureAndTheRelayLimitDetail() {
        let outcome = SSHClientSession.preflightFailureOutcome(
            for: AgenTTYRelayFallbackFailure(
                directFailure: AgenTTYHostReachabilityError.timedOut(host: "mini", port: 22, timeoutSeconds: 3),
                relayFailure: AgenTTYSSHRelayError.resourceLimit("3 of 3 relay sessions in use")
            )
        )

        #expect(outcome.rawReason.contains("mini"))
        #expect(AgenTTYSSHRecoveryGuidance.guidance(for: outcome).message.hasSuffix("3 of 3 relay sessions in use"))
    }

    @Test
    func keyInstallFailureNamesWhatTheHostReported() {
        let error = AgenTTYSSHKeyInstallError(
            failure: .remote(exitStatus: 1, capturedOutput: "\nmkdir: /home/agentty/.ssh: Permission denied\n")
        )
        let outcome = SSHClientSession.preShellFailureOutcome(for: error)
        let guidance = AgenTTYSSHRecoveryGuidance.guidance(for: outcome)

        #expect(outcome.category == .keyInstallFailed(hostMessage: "mkdir: /home/agentty/.ssh: Permission denied"))
        #expect(!outcome.shouldReconnect)
        #expect(guidance.message.contains("~/.ssh/authorized_keys"))
        #expect(guidance.message.contains("mkdir: /home/agentty/.ssh: Permission denied"))
    }

    @Test
    func keyInstallFailureWithoutOutputClaimsNoCause() {
        let outcome = SSHClientSession.preShellFailureOutcome(
            for: AgenTTYSSHKeyInstallError(failure: .remote(exitStatus: 1, capturedOutput: "  \n"))
        )

        #expect(outcome.category == .keyInstallFailed(hostMessage: nil))
        #expect(!AgenTTYSSHRecoveryGuidance.guidance(for: outcome).message.contains("reported"))
    }

    @Test
    func unsupportedPlatformNamesTheDetectedSystem() {
        let outcome = SSHClientSession.preShellFailureOutcome(
            for: AgenTTYHostRuntimeProvisionError.unsupportedHostPlatform(operatingSystem: "FreeBSD", architecture: "amd64")
        )
        let guidance = AgenTTYSSHRecoveryGuidance.guidance(for: outcome)

        #expect(guidance.message.contains("FreeBSD on amd64"))
    }

    @Test
    func aLostCommandChannelRetriesInsteadOfBlaming() {
        let outcome = SSHClientSession.preShellFailureOutcome(for: SSHCommandFailure.channelFailed)

        #expect(outcome.category == .other)
        #expect(outcome.shouldReconnect)
    }

    @Test
    func remoteFailureKeepsABoundedTailOfItsOutput() {
        let failure = SSHCommandFailure.remote(exitStatus: 2, capturedOutput: String(repeating: "x", count: 5_000) + "\nlast line")

        guard case .remote(_, let output) = failure else {
            Issue.record("expected a remote failure")
            return
        }
        #expect(output.count == 1_024)
        #expect(failure.hostMessage == "last line")
    }

    @Test(arguments: [
        NoticeCase(.connectTimeout, .localNetwork, networkSatisfied: true, "mini.local", "network"),
        NoticeCase(.networkError, .tailscale, networkSatisfied: true, "mini.local", "Tailscale"),
        NoticeCase(.connectTimeout, .publicInternet, networkSatisfied: nil, "mini.local", "firewall"),
        NoticeCase(.connectTimeout, .tailscale, networkSatisfied: false, "network", "Wi-Fi"),
        NoticeCase(.dnsFailure, .localNetwork, networkSatisfied: true, "mini.local", "IP address"),
        NoticeCase(.transportClosed, .localNetwork, networkSatisfied: true, "closed", "SSH server"),
        NoticeCase(.relayConnectorOffline, .publicInternet, networkSatisfied: true, "mini.local", "offline"),
        NoticeCase(.relayUnavailable, .publicInternet, networkSatisfied: true, "Relay", "direct"),
        NoticeCase(.shellClosed, .relay, networkSatisfied: true, "lost", "trying"),
    ])
    func retryNoticeNamesTheLikelyRemedy(_ notice: NoticeCase) {
        let failure = AgenTTYSSHRetryFailure(
            outcome: AgenTTYSSHTerminationOutcome(
                category: notice.category,
                failureStage: .tcpConnect,
                rawReason: "test",
                wasReady: false,
                shouldReconnect: true
            ),
            method: notice.method,
            address: "mini.local"
        )

        let result = AgenTTYSSHRecoveryGuidance.retryNotice(for: failure, networkSatisfied: notice.networkSatisfied)
        #expect(result.headline.localizedCaseInsensitiveContains(notice.headline))
        #expect(result.hint.localizedCaseInsensitiveContains(notice.hint))
    }
}

struct PreflightCase: Sendable, CustomTestStringConvertible {
    let error: any Error
    let category: AgenTTYSSHDisconnectCategory
    let reconnects: Bool
    let detail: String

    init(_ error: any Error, _ category: AgenTTYSSHDisconnectCategory, reconnects: Bool, detail: String) {
        self.error = error
        self.category = category
        self.reconnects = reconnects
        self.detail = detail
    }

    var testDescription: String { "\(category)" }
}

struct NoticeCase: Sendable, CustomTestStringConvertible {
    let category: AgenTTYSSHDisconnectCategory
    let method: AgenTTYHostConnectionMethod
    let networkSatisfied: Bool?
    let headline: String
    let hint: String

    init(
        _ category: AgenTTYSSHDisconnectCategory,
        _ method: AgenTTYHostConnectionMethod,
        networkSatisfied: Bool?,
        _ headline: String,
        _ hint: String
    ) {
        self.category = category
        self.method = method
        self.networkSatisfied = networkSatisfied
        self.headline = headline
        self.hint = hint
    }

    var testDescription: String { "\(category) via \(method.rawValue)" }
}

struct PreShellFailureCase: Sendable, CustomTestStringConvertible {
    let error: any Error
    let stage: AgenTTYSSHFailureStage
    let remedy: String

    var testDescription: String { "\(stage)" }
}

private final class FixedUserAuthenticationDelegate: NIOSSHServerUserAuthenticationDelegate, Sendable {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .publicKey
    let accepts: Bool

    init(accepts: Bool) {
        self.accepts = accepts
    }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        responsePromise.succeed(accepts ? .success : .failure)
    }
}

private final class LoopbackExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let execStatus: @Sendable (String) -> Int?

    init(execStatus: @escaping @Sendable (String) -> Int?) {
        self.execStatus = execStatus
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let request = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        guard let status = execStatus(request.command) else { return }
        let channel = context.channel
        if request.wantReply {
            channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        }
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: status))
            .whenComplete { _ in channel.close(promise: nil) }
    }
}

private struct LoopbackSSHServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let port: Int

    static func start(hostKey: NIOSSHPrivateKey) async throws -> LoopbackSSHServer {
        try await start(hostKey: hostKey, acceptsAuthentication: false, execStatus: { _ in nil })
    }

    static func start(
        hostKey: NIOSSHPrivateKey,
        acceptsAuthentication: Bool,
        execStatus: @escaping @Sendable (String) -> Int?
    ) async throws -> LoopbackSSHServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(
                        NIOSSHHandler(
                            role: .server(
                                SSHServerConfiguration(
                                    hostKeys: [hostKey],
                                    userAuthDelegate: FixedUserAuthenticationDelegate(accepts: acceptsAuthentication)
                                )
                            ),
                            allocator: child.allocator,
                            inboundChildChannelInitializer: { sessionChannel, _ in
                                sessionChannel.eventLoop.makeCompletedFuture {
                                    try sessionChannel.pipeline.syncOperations.addHandler(
                                        LoopbackExecHandler(execStatus: execStatus)
                                    )
                                }
                            }
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = try #require(channel.localAddress?.port)
        return LoopbackSSHServer(group: group, channel: channel, port: port)
    }

    func shutdown() async throws {
        try await channel.close()
        try await group.shutdownGracefully()
    }
}

private final class SessionProbe: Sendable {
    private struct State {
        var provisionCount = 0
        var progress: [SSHClientSession.Progress] = []
    }

    private let state = Mutex(State())

    var provisionCount: Int { state.withLock { $0.provisionCount } }
    var progress: [SSHClientSession.Progress] { state.withLock { $0.progress } }

    func recordProvision() {
        state.withLock { $0.provisionCount += 1 }
    }

    func record(_ progress: SSHClientSession.Progress) {
        state.withLock { $0.progress.append(progress) }
    }
}
