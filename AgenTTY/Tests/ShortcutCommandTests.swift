import Foundation
import Testing
@testable import AgenTTY_iOS

@Suite
@MainActor
struct ShortcutCommandTests {
    @Test
    func backgroundTimeoutAcceptsDocumentedBounds() {
        #expect(AgenTTYRunShellCommandIntent.backgroundTimeoutRange.contains(1))
        #expect(AgenTTYRunShellCommandIntent.backgroundTimeoutRange.contains(10))
        #expect(AgenTTYRunShellCommandIntent.backgroundTimeoutRange.contains(20))
        #expect(!AgenTTYRunShellCommandIntent.backgroundTimeoutRange.contains(0))
        #expect(!AgenTTYRunShellCommandIntent.backgroundTimeoutRange.contains(21))
    }

    @Test
    func tmuxCommandTransportsShellTextAsBase64() {
        let command = "printf 'agentty-shortcut-raw-sentinel-92f4';\nwhoami"
        let encodedCommand = Data(command.utf8).base64EncodedString()

        let script = TerminalBridge.tmuxCreateWindowAndRunCommand(
            command,
            maxShellCount: 10,
            reuseRightmostWorkingDirectory: true
        )

        #expect(script.contains("COMMAND_BASE64='\(encodedCommand)'"))
        #expect(!script.contains(command))
        #expect(script.contains("new-window -d"))
        #expect(script.contains("load-buffer -"))
        #expect(script.contains("paste-buffer -p -d"))
        #expect(script.contains("send-keys"))
        #expect(script.contains("Enter"))
    }

    @Test
    func tmuxCommandEnforcesAtLeastOneShellSlot() {
        let script = TerminalBridge.tmuxCreateWindowAndRunCommand(
            "true",
            maxShellCount: 0,
            reuseRightmostWorkingDirectory: false
        )

        #expect(script.contains("MAX_SHELL_COUNT=1\n"))
        #expect(script.contains(#"-ge "$MAX_SHELL_COUNT""#))
    }

    @Test
    func foregroundCommandsRemainOrderedUntilCompleted() async throws {
        let flavor = AgenTTYBuildFlavor.dev
        let suite = "ShortcutCommandTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let materialStore = AgenTTYSSHKeyMaterialStore(flavor: flavor)
        let context = AgenTTYShortcutExecutionContext(
            hostStore: AgenTTYHostStore(userDefaults: defaults, flavor: flavor),
            keyMaterialStore: materialStore,
            passwordStore: AgenTTYSSHPasswordStore(flavor: flavor),
            trustedHostKeyStore: AgenTTYTrustedHostKeyStore(userDefaults: defaults, flavor: flavor),
            lifetimeAccessController: AgenTTYLifetimeAccessController(flavor: flavor)
        )
        let hostID = UUID()

        let firstTask = Task.immediate { @MainActor in
            try await context.enqueueForegroundCommand("first", hostID: hostID)
        }
        let secondTask = Task.immediate { @MainActor in
            try await context.enqueueForegroundCommand("second", hostID: hostID)
        }
        defer {
            firstTask.cancel()
            secondTask.cancel()
        }

        let first = try #require(context.pendingForegroundCommand)
        try #require(first.command == "first")
        context.completeForegroundCommand(id: first.id, succeeded: true)
        let second = try #require(context.pendingForegroundCommand)
        try #require(second.command == "second")
        context.completeForegroundCommand(id: second.id, succeeded: true)
        #expect(context.pendingForegroundCommand == nil)
        try await firstTask.value
        try await secondTask.value
    }
}
