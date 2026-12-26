import Foundation
@unsafe @preconcurrency import NIOCore

enum AgenTTYSSHCommandExecutionError: Error, Sendable {
    case commandFailed(SSHCommandFailure)
    case disconnected(AgenTTYSSHTerminationOutcome)
}

@MainActor
enum AgenTTYSSHCommandExecutor {
    static func run(
        _ command: String,
        on host: AgenTTYHost,
        timeoutSeconds: Int,
        keyMaterialStore: AgenTTYSSHKeyMaterialStore,
        passwordStore: AgenTTYSSHPasswordStore,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    ) async throws -> String {
        let userAuthentication = try await AgenTTYSSHUserAuthenticationResolver.resolve(
            keyMaterialStore: keyMaterialStore,
            passwordStore: passwordStore,
            connectionTarget: host.connectionTarget
        )
        let route = try await AgenTTYConnectionRouteResolver.resolve(for: host)

        do {
            let output = try await run(
                command,
                connectionTarget: route.connectionTarget,
                userAuthentication: userAuthentication,
                timeoutSeconds: timeoutSeconds,
                trustedHostKeyStore: trustedHostKeyStore
            )
            if route.mode == .direct {
                AgenTTYConnectionRouteResolver.recordDirectRouteSuccess(for: host.id)
            }
            route.bridge?.close()
            return output
        } catch {
            if route.mode == .direct,
               let executionError = error as? AgenTTYSSHCommandExecutionError {
                switch executionError {
                case .commandFailed:
                    AgenTTYConnectionRouteResolver.recordDirectRouteSuccess(for: host.id)
                case .disconnected(let outcome) where outcome.category.isNetworkClass:
                    AgenTTYConnectionRouteResolver.recordDirectRouteFailure(for: host.id)
                case .disconnected:
                    break
                }
            }
            route.bridge?.close()
            throw error
        }
    }

    private static func run(
        _ command: String,
        connectionTarget: AgenTTYConnectionTarget,
        userAuthentication: AgenTTYSSHUserAuthentication,
        timeoutSeconds: Int,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    ) async throws -> String {
        let execution = AgenTTYSSHOneShotSession<String>()
        let timeout = TimeAmount.seconds(Int64(max(timeoutSeconds, 1)))
        return try await execution.run {
            SSHClientSession(
                connectionTarget: connectionTarget,
                userAuthentication: userAuthentication,
                trustedHostKeyStore: trustedHostKeyStore,
                purpose: .oneOffCommands,
                outputHandler: { _ in },
                readyHandler: { [weak execution] in
                    guard let execution, let session = execution.session else { return }
                    Task {
                        let result = await session.runCommand(command, timeout: timeout)
                        execution.finish(with: result.mapError(AgenTTYSSHCommandExecutionError.commandFailed))
                    }
                },
                disconnectHandler: { [weak execution] outcome in
                    execution?.finish(with: .failure(AgenTTYSSHCommandExecutionError.disconnected(outcome)))
                }
            )
        }
    }
}
