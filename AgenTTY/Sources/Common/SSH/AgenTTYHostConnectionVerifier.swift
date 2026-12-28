import Foundation

enum AgenTTYHostConnectionVerifier {
    static func verify(
        connectionTarget: AgenTTYConnectionTarget,
        userAuthentication: AgenTTYSSHUserAuthentication,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
        acceptedOpenSSHPublicKeys: [String],
        preShellProvisioner: (@Sendable (SSHClientSession) async throws -> Void)? = nil
    ) async throws -> AgenTTYHostConnectionVerificationResult {
        let verification = AgenTTYSSHOneShotSession<AgenTTYHostConnectionVerificationResult>()
        return try await verification.run {
            let session = SSHClientSession(
                connectionTarget: connectionTarget,
                userAuthentication: userAuthentication,
                trustedHostKeyStore: trustedHostKeyStore,
                acceptedOpenSSHPublicKeys: acceptedOpenSSHPublicKeys,
                storesValidatedHostKey: false,
                preShellProvisioner: preShellProvisioner,
                outputHandler: { _ in },
                readyHandler: { [weak verification] in
                    verification?.finish(with: .success(.succeeded))
                },
                disconnectHandler: { [weak verification] outcome in
                    verification?.finish(with: .success(.failed(outcome)))
                }
            )
            session.updateWindowSize(TerminalWindowSize(columns: 120, rows: 32, widthPx: 1200, heightPx: 900))
            return session
        }
    }
}
