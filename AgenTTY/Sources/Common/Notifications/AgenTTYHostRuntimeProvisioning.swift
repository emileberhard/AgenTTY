import CryptoKit
import Foundation

enum AgenTTYHostRuntimeProvisionError: LocalizedError {
    case missingAsset(String)
    case remoteWriteFailed(String)
    case remoteCommandFailed(String)
    case hostPlatformDetectionFailed(String)
    case unsupportedHostPlatform(operatingSystem: String, architecture: String)

    var errorDescription: String? {
        switch self {
        case .missingAsset(let name):
            "Missing bundled host runtime asset: \(name)."
        case .remoteWriteFailed(let path):
            "Failed to upload remote host runtime asset: \(path)."
        case .remoteCommandFailed(let output):
            "Remote host runtime command failed: \(output)"
        case .hostPlatformDetectionFailed(let output):
            "Failed to detect remote host platform: \(output)"
        case .unsupportedHostPlatform(let operatingSystem, let architecture):
            "Unsupported remote host platform: \(operatingSystem) \(architecture)"
        }
    }
}

enum AgenTTYRemoteHostPlatform: String, Sendable {
    case darwinArm64 = "darwin-arm64"
    case darwinX86_64 = "darwin-x86_64"
    case linuxArm64 = "linux-arm64"
    case linuxX86_64 = "linux-x86_64"

    static func detect(ssh: SSHClientSession) async throws -> Self {
        let trimmedOutput = try await ssh.runCommand("uname -s && uname -m").get()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let lines = trimmedOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard lines.count >= 2 else {
            throw AgenTTYHostRuntimeProvisionError.hostPlatformDetectionFailed(trimmedOutput)
        }

        guard let platform = parse(operatingSystem: lines[0].lowercased(), architecture: lines[1].lowercased()) else {
            throw AgenTTYHostRuntimeProvisionError.unsupportedHostPlatform(
                operatingSystem: AgenTTYDisplayText.sanitized(lines[0], maximumLength: 40),
                architecture: AgenTTYDisplayText.sanitized(lines[1], maximumLength: 40)
            )
        }

        return platform
    }

    private static func parse(operatingSystem: String, architecture: String) -> Self? {
        switch (operatingSystem, architecture) {
        case ("darwin", "arm64"), ("darwin", "aarch64"):
            .darwinArm64
        case ("darwin", "x86_64"), ("darwin", "amd64"):
            .darwinX86_64
        case ("linux", "arm64"), ("linux", "aarch64"):
            .linuxArm64
        case ("linux", "x86_64"), ("linux", "amd64"):
            .linuxX86_64
        default:
            nil
        }
    }
}

private nonisolated struct AgenTTYRemoteFileRequirement: Sendable {
    let remotePath: String
    let executable: Bool
}

private nonisolated struct AgenTTYHostRuntimeAssetSpec: Sendable {
    let bundleRelativePath: String
    let remotePath: String
    let executable: Bool

    var wrappedCommand: AgenTTYWrappedCommand? {
        AgenTTYWrappedCommand.allCases.first { $0.wrapperRemotePath == remotePath }
    }
}

private nonisolated enum AgenTTYWrappedCommand: String, CaseIterable, Sendable {
    case claude
    case codex

    var wrapperRemotePath: String {
        switch self {
        case .claude:
            AgenTTYHostRuntime.claudeWrapperRemotePath
        case .codex:
            AgenTTYHostRuntime.codexWrapperRemotePath
        }
    }

    var realpathRemotePath: String {
        switch self {
        case .claude:
            AgenTTYHostRuntime.claudeRealpathRemotePath
        case .codex:
            AgenTTYHostRuntime.codexRealpathRemotePath
        }
    }
}

private nonisolated enum AgenTTYHostRuntimeAssetGroup: String, Sendable {
    case runtime
    case notifications

    var logLabel: String {
        switch self {
        case .runtime:
            "host runtime"
        case .notifications:
            "host agent integration"
        }
    }

    var versionRemotePath: String {
        switch self {
        case .runtime:
            AgenTTYHostRuntime.runtimeAssetsVersionRemotePath
        case .notifications:
            AgenTTYHostRuntime.notificationAssetsVersionRemotePath
        }
    }

    var specs: [AgenTTYHostRuntimeAssetSpec] {
        switch self {
        case .runtime:
            Self.runtimeSpecs
        case .notifications:
            Self.notificationSpecs
        }
    }

    var presenceRequirements: [AgenTTYRemoteFileRequirement] {
        specs.filter { $0.wrappedCommand == nil }.map {
            AgenTTYRemoteFileRequirement(remotePath: $0.remotePath, executable: $0.executable)
        }
    }

    private static let runtimeSpecs = [
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "ThirdPartyNotices.txt",
            remotePath: "\(AgenTTYHostRuntime.rootRemotePath)/share/THIRD-PARTY-NOTICES.txt",
            executable: false
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/agentty-log.sh",
            remotePath: AgenTTYHostRuntime.logHelperRemotePath,
            executable: false
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/agentty-bootstrap.sh",
            remotePath: AgenTTYHostRuntime.bootstrapScriptRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/agentty-shell.sh",
            remotePath: AgenTTYHostRuntime.shellWrapperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/agentty-manifest.sh",
            remotePath: AgenTTYHostRuntime.manifestHelperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/tmux-wrapper.sh",
            remotePath: AgenTTYHostRuntime.tmuxWrapperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/shell/zsh/.zshenv",
            remotePath: "$HOME/.agentty/config/shell/zsh/.zshenv",
            executable: false
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/shell/zsh/.zshrc",
            remotePath: "$HOME/.agentty/config/shell/zsh/.zshrc",
            executable: false
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/shell/bashrc",
            remotePath: "$HOME/.agentty/config/shell/bashrc",
            executable: false
        ),
    ]

    private static let notificationSpecs = [
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/agentty-notify.sh",
            remotePath: AgenTTYHostRuntime.notifyWrapperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/claude-wrapper.sh",
            remotePath: AgenTTYHostRuntime.claudeWrapperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/codex-wrapper.sh",
            remotePath: AgenTTYHostRuntime.codexWrapperRemotePath,
            executable: true
        ),
        AgenTTYHostRuntimeAssetSpec(
            bundleRelativePath: "notifications/claude-settings.json",
            remotePath: AgenTTYHostRuntime.claudeSettingsRemotePath,
            executable: false
        ),
    ]
}

private nonisolated struct AgenTTYLoadedHostRuntimeAsset: Sendable {
    let spec: AgenTTYHostRuntimeAssetSpec
    let data: Data
}

private nonisolated struct AgenTTYLoadedHostRuntimeAssets: Sendable {
    let group: AgenTTYHostRuntimeAssetGroup
    let assets: [AgenTTYLoadedHostRuntimeAsset]
    let version: String
}

private struct AgenTTYInstalledHostRuntime: Sendable {
    let hostPlatform: AgenTTYRemoteHostPlatform?
    let assetsVersions: [AgenTTYHostRuntimeAssetGroup: String]
    let presentAssetGroups: Set<AgenTTYHostRuntimeAssetGroup>
    let payloadVersion: String?
    let isPayloadIntact: Bool
    let presentWrappers: Set<AgenTTYWrappedCommand>
    let shellPath: String?
    let recordedShellPath: String?
    let commandPaths: [AgenTTYWrappedCommand: String]
    let recordedCommandPaths: [AgenTTYWrappedCommand: String]
    let isCodexNotifyPreserved: Bool
}

private struct AgenTTYRemoteNotifyConfig: Encodable, Sendable {
    let url: String
    let relayToken: String
    let expiresAtEpochSeconds: Int64

    enum CodingKeys: String, CodingKey {
        case url
        case relayToken = "relay_token"
        case expiresAtEpochSeconds = "expires_at_epoch_seconds"
    }
}

private actor AgenTTYHostRuntimeBundleCache {
    private var cachedAssets: [AgenTTYHostRuntimeAssetGroup: AgenTTYLoadedHostRuntimeAssets] = [:]

    func loadedAssets(for group: AgenTTYHostRuntimeAssetGroup) throws -> AgenTTYLoadedHostRuntimeAssets {
        if let cached = cachedAssets[group] {
            return cached
        }

        var hasher = SHA256()
        let assets = try group.specs.map { spec in
            let data = try Self.assetData(for: spec)
            hasher.update(data: Data(spec.bundleRelativePath.utf8))
            hasher.update(data: Data(spec.remotePath.utf8))
            hasher.update(data: Data(spec.executable ? [1] : [0]))
            hasher.update(data: data)
            return AgenTTYLoadedHostRuntimeAsset(spec: spec, data: data)
        }
        let loadedAssets = AgenTTYLoadedHostRuntimeAssets(
            group: group,
            assets: assets,
            version: hasher.finalize().lowercaseHexString
        )
        cachedAssets[group] = loadedAssets
        return loadedAssets
    }

    private static func assetData(
        for spec: AgenTTYHostRuntimeAssetSpec
    ) throws -> Data {
        guard let resourceURL = Bundle.main.resourceURL else {
            throw AgenTTYHostRuntimeProvisionError.missingAsset(spec.bundleRelativePath)
        }

        let assetURL = resourceURL.appendingPathComponent(spec.bundleRelativePath)
        EsmaLog.terminal.info(
            "host runtime asset resolved path=\(spec.bundleRelativePath, privacy: .public)"
        )

        do {
            return try Data(contentsOf: assetURL)
        } catch {
            EsmaLog.terminal.error(
                "host runtime asset missing path=\(spec.bundleRelativePath, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            throw AgenTTYHostRuntimeProvisionError.missingAsset(spec.bundleRelativePath)
        }
    }
}

enum AgenTTYHostRuntimeProvisioner {
    private static let bundleCache = AgenTTYHostRuntimeBundleCache()
    private static let artifactStore = AgenTTYHostRuntimeArtifactStore.shared
    private static let requiredManagedTerminfoEntryNames = [
        "xterm-256color",
        "tmux-256color",
    ]

    private enum RelayConnectorStatus {
        case notInstalled
        case current
        case stale
    }

    /// Prepares the base host runtime before the shell channel opens.
    ///
    /// One SSH round trip reports everything already installed and performs the
    /// idempotent housekeeping writes; only what is missing or stale is uploaded.
    static func prepareBaseRuntime(ssh: SSHClientSession) async throws {
        let preparationStartedAt = DispatchTime.now().uptimeNanoseconds
        let installed = try await inspectInstalledRuntime(ssh: ssh)
        EsmaLog.terminal.info(
            "host runtime inspected elapsed_ms=\(EsmaDiagnostics.elapsedMilliseconds(since: preparationStartedAt))"
        )

        let hostPlatform = if let installedPlatform = installed.hostPlatform {
            installedPlatform
        } else {
            try await AgenTTYRemoteHostPlatform.detect(ssh: ssh)
        }
        let runtimeAssets = try await bundleCache.loadedAssets(for: .runtime)
        _ = try await syncAssetsIfNeeded(runtimeAssets, installed: installed, hostPlatform: hostPlatform, ssh: ssh)
        let agentAssets = try await bundleCache.loadedAssets(for: .notifications)
        let agentAssetsWereCurrent = try await syncAssetsIfNeeded(
            agentAssets,
            installed: installed,
            hostPlatform: hostPlatform,
            ssh: ssh
        )

        let payloadWasCurrent: Bool
        if installed.isPayloadIntact,
           installed.hostPlatform != nil,
           let payloadVersion = installed.payloadVersion,
           payloadVersion == AgenTTYBuildFlavor.current().expectedHostRuntimeVersionHint {
            EsmaLog.terminal.info("host runtime payload verified current")
            payloadWasCurrent = true
        } else {
            payloadWasCurrent = try await syncRuntimePayloadIfNeeded(
                hostPlatform: hostPlatform,
                installed: installed,
                ssh: ssh
            )
        }

        let shellPath = installed.shellPath ?? "/bin/sh"
        if installed.recordedShellPath != shellPath {
            try await writeRemoteFile(
                Data(shellPath.utf8),
                remotePath: AgenTTYHostRuntime.shellRealpathRemotePath,
                ssh: ssh
            )
            EsmaLog.terminal.info("host runtime wrote shell realpath=\(shellPath, privacy: .public)")
        }

        do {
            for asset in agentAssets.assets {
                guard let command = asset.spec.wrappedCommand else { continue }
                try await syncWrapper(
                    for: command,
                    data: asset.data,
                    installed: installed,
                    isCurrent: agentAssetsWereCurrent && installed.presentWrappers.contains(command),
                    ssh: ssh
                )
            }
            if installed.commandPaths[.codex] != nil, !(payloadWasCurrent && installed.isCodexNotifyPreserved) {
                _ = try await ssh.runCommand(
                    "\(AgenTTYHostRuntime.notifyBinaryRemotePath) preserve-codex-notify"
                ).get()
            }
        } catch {
            EsmaLog.terminal.error(
                "host agent integration setup failed error=\(String(describing: error), privacy: .public)"
            )
        }
        EsmaLog.terminal.info(
            "host runtime preparation complete elapsed_ms=\(EsmaDiagnostics.elapsedMilliseconds(since: preparationStartedAt))"
        )
    }

    /// Refreshes an existing persistent relay connector after interactive SSH
    /// is already ready. Callers must only run this over a direct connection:
    /// replacing the connector while using its relay would sever that session.
    static func refreshRelayConnectorIfNeeded(ssh: SSHClientSession) async throws -> Bool {
        try Task.checkCancellation()
        let hostPlatform = try await AgenTTYRemoteHostPlatform.detect(ssh: ssh)
        guard let artifact = try await artifactStore.hostConnectorReference(
            for: hostPlatform,
            buildFlavor: .current()
        ) else {
            EsmaLog.terminal.notice(
                "relay connector maintenance skipped: manifest has no connector target=\(hostPlatform.rawValue, privacy: .public)"
            )
            return false
        }

        try Task.checkCancellation()
        switch try await relayConnectorStatus(expectedSHA256: artifact.sha256, ssh: ssh) {
        case .notInstalled:
            EsmaLog.terminal.info("relay connector maintenance skipped: connector is not installed")
            return false
        case .current:
            EsmaLog.terminal.info(
                "relay connector already current runtime_version=\(artifact.runtimeVersion, privacy: .public) target=\(hostPlatform.rawValue, privacy: .public)"
            )
            return false
        case .stale:
            break
        }

        try Task.checkCancellation()
        let connectorData = try await artifactStore.hostConnectorData(for: artifact)
        let candidatePath = "\(AgenTTYHostRuntime.hostConnectorBinaryRemotePath).update.\(UUID().uuidString.lowercased())"
        do {
            try Task.checkCancellation()
            try await writeRemoteFile(
                connectorData,
                remotePath: candidatePath,
                executable: true,
                ssh: ssh
            )
            try Task.checkCancellation()
            let command = relayConnectorActivationCommand(candidateRemotePath: candidatePath)
            let output = try await ssh.runCommand(command).get()
            EsmaLog.terminal.notice(
                "relay connector refreshed runtime_version=\(artifact.runtimeVersion, privacy: .public) target=\(hostPlatform.rawValue, privacy: .public) result=\(output.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)"
            )
            return true
        } catch {
            try? await removeRemoteFiles([candidatePath], ssh: ssh)
            throw error
        }
    }

    private static func relayConnectorStatus(
        expectedSHA256: String,
        ssh: SSHClientSession
    ) async throws -> RelayConnectorStatus {
        let expectedSHA256Literal = SSHClientSession.shellSingleQuoted(
            expectedSHA256.lowercased()
        )
        let command = """
        set -e
        connector_path="\(AgenTTYHostRuntime.hostConnectorBinaryRemotePath)"
        config_path="\(AgenTTYHostRuntime.hostConnectorConfigRemotePath)"
        if [ ! -f "$config_path" ]; then
          printf 'not_installed'
          exit 0
        fi
        if [ ! -x "$connector_path" ]; then
          printf 'stale'
          exit 0
        fi
        if command -v sha256sum >/dev/null 2>&1; then
          actual_sha256="$(sha256sum "$connector_path")"
        elif command -v shasum >/dev/null 2>&1; then
          actual_sha256="$(shasum -a 256 "$connector_path")"
        else
          printf 'checksum_unavailable'
          exit 0
        fi
        actual_sha256="${actual_sha256%% *}"
        expected_sha256=\(expectedSHA256Literal)
        if [ "$actual_sha256" = "$expected_sha256" ]; then
          printf 'current'
        else
          printf 'stale'
        fi
        """
        let status = try await ssh.runCommand(command).get()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case "not_installed":
            return .notInstalled
        case "current":
            return .current
        case "stale":
            return .stale
        default:
            throw AgenTTYHostRuntimeProvisionError.remoteCommandFailed(
                "Unable to verify relay connector checksum: \(status)"
            )
        }
    }

    nonisolated static func relayConnectorActivationCommand(candidateRemotePath: String) -> String {
        """
        set -e
        target_path="\(AgenTTYHostRuntime.hostConnectorBinaryRemotePath)"
        candidate_path="\(candidateRemotePath)"
        config_path="\(AgenTTYHostRuntime.hostConnectorConfigRemotePath)"
        cleanup() {
          rm -f "$candidate_path"
        }
        trap cleanup 0 1 2 15
        [ -f "$config_path" ]
        "$candidate_path" probe-control --config "$config_path"
        mv -f "$candidate_path" "$target_path"
        trap - 0 1 2 15

        expected_command="$target_path --config $config_path"
        process_list="$(ps -ww -Ao pid=,command= 2>/dev/null || true)"
        restarted=0
        while read -r pid command; do
          [ -n "$pid" ] || continue
          if [ "$command" = "$expected_command" ] && kill -TERM "$pid" 2>/dev/null; then
            restarted=$((restarted + 1))
          fi
        done <<EOF
        $process_list
        EOF
        printf 'updated restarted=%s' "$restarted"
        """
    }

    /// Reports every installed fact provisioning depends on in one remote
    /// script, which also performs the unconditional idempotent housekeeping
    /// (tmux session-name contract, legacy file cleanup).
    private static func inspectInstalledRuntime(
        ssh: SSHClientSession
    ) async throws -> AgenTTYInstalledHostRuntime {
        let assetGroups: [AgenTTYHostRuntimeAssetGroup] = [.runtime, .notifications]
        let payloadRequirements = [
            AgenTTYHostRuntime.tmuxBinaryRemotePath,
            AgenTTYHostRuntime.notifyBinaryRemotePath,
        ].map { AgenTTYRemoteFileRequirement(remotePath: $0, executable: true) }
        let wrapperRequirements = AgenTTYWrappedCommand.allCases.map {
            AgenTTYRemoteFileRequirement(remotePath: $0.wrapperRemotePath, executable: true)
        }
        let presenceChecks = (
            assetGroups.map { presenceCheckScript(for: $0.presenceRequirements, keyPrefix: $0.rawValue) }
                + [
                    presenceCheckScript(for: payloadRequirements, keyPrefix: "payload"),
                    presenceCheckScript(for: wrapperRequirements, keyPrefix: "wrapper"),
                ]
        ).joined(separator: "\n")
        let terminfoChecks = requiredManagedTerminfoEntryNames.enumerated().map { index, entryName in
            """
            if [ -d "\(AgenTTYHostRuntime.terminfoRootRemotePath)" ] && \
            find "\(AgenTTYHostRuntime.terminfoRootRemotePath)" -type f -name "\(entryName)" -print -quit | grep -q .; then
              printf 'terminfo_\(index)=ok\\n'
            else
              printf 'terminfo_\(index)=missing\\n'
            fi
            """
        }.joined(separator: "\n")
        let integrityCheck = runtimePayloadIntegrityCheckScript(
            successCommand: "payload_intact=yes; printf 'payload_integrity=ok\\n'",
            failureCommand: "payload_intact=no; printf 'payload_integrity=invalid\\n'"
        )
        let sessionNamePath = AgenTTYHostRuntime.tmuxSessionNameRemotePath
        let sessionNameLiteral = SSHClientSession.shellSingleQuoted(AgenTTYHostRuntime.tmuxSessionName)
        let legacyPaths = AgenTTYHostRuntime.legacyRemotePaths.joined(separator: " ")

        let output = try await ssh.runCommand("""
        set +e
        umask 077
        printf 'runtime_version=%s\\n' "$(cat "\(AgenTTYHostRuntime.runtimeAssetsVersionRemotePath)" 2>/dev/null || true)"
        printf 'notifications_version=%s\\n' "$(cat "\(AgenTTYHostRuntime.notificationAssetsVersionRemotePath)" 2>/dev/null || true)"
        printf 'payload_version=%s\\n' "$(cat "\(AgenTTYHostRuntime.binaryRuntimeVersionRemotePath)" 2>/dev/null || true)"
        printf 'platform=%s\\n' "$(cat "\(AgenTTYHostRuntime.hostPlatformRemotePath)" 2>/dev/null || true)"
        \(presenceChecks)
        \(terminfoChecks)
        \(integrityCheck)
        \(commandLookupScript)
        if mkdir -p "$HOME/.agentty/config" \
          && printf %s \(sessionNameLiteral) > "\(sessionNamePath).part.$$" \
          && mv "\(sessionNamePath).part.$$" "\(sessionNamePath)" \
          && chmod 600 "\(sessionNamePath)"; then
          rm -f \(legacyPaths)
          printf 'housekeeping=done\\n'
        else
          printf 'housekeeping=failed\\n'
        fi
        """).get()
        let values = parseKeyValues(output)

        guard values["housekeeping"] == "done" else {
            throw AgenTTYHostRuntimeProvisionError.remoteWriteFailed(sessionNamePath)
        }
        guard values["payload_integrity"] != nil else {
            throw AgenTTYHostRuntimeProvisionError.remoteCommandFailed("Host runtime inspection was incomplete.")
        }

        func allPresent(_ keyPrefix: String, count: Int) -> Bool {
            (0..<count).allSatisfy { values["\(keyPrefix)_\($0)"] == "ok" }
        }
        return AgenTTYInstalledHostRuntime(
            hostPlatform: values["platform"].flatMap(AgenTTYRemoteHostPlatform.init(rawValue:)),
            assetsVersions: Dictionary(uniqueKeysWithValues: assetGroups.compactMap { group in
                values["\(group.rawValue)_version"].map { (group, $0) }
            }),
            presentAssetGroups: Set(assetGroups.filter {
                allPresent($0.rawValue, count: $0.presenceRequirements.count)
            }),
            payloadVersion: values["payload_version"],
            isPayloadIntact: values["payload_integrity"] == "ok"
                && allPresent("payload", count: payloadRequirements.count)
                && allPresent("terminfo", count: requiredManagedTerminfoEntryNames.count),
            presentWrappers: Set(AgenTTYWrappedCommand.allCases.enumerated().compactMap { index, command in
                values["wrapper_\(index)"] == "ok" ? command : nil
            }),
            shellPath: values["shell"],
            recordedShellPath: values["installed_shell"],
            commandPaths: commandPaths(in: values, keyPrefix: ""),
            recordedCommandPaths: commandPaths(in: values, keyPrefix: "installed_"),
            isCodexNotifyPreserved: values["codex_notify"] == "preserved"
        )
    }

    private static func commandPaths(
        in values: [String: String],
        keyPrefix: String
    ) -> [AgenTTYWrappedCommand: String] {
        Dictionary(uniqueKeysWithValues: AgenTTYWrappedCommand.allCases.compactMap { command in
            values["\(keyPrefix)\(command.rawValue)"].map { (command, $0) }
        })
    }

    private static let commandLookupScript = """
    AGENTTY_BIN="$HOME/.agentty/bin"

    resolve_real() {
      command_name="$1"
      filtered_path=''
      remaining="$PATH:"
      while [ -n "$remaining" ]; do
        entry="${remaining%%:*}"
        remaining="${remaining#*:}"
        if [ "${entry%/}" = "$AGENTTY_BIN" ]; then
          continue
        fi
        if [ -z "$filtered_path" ]; then
          filtered_path="$entry"
        else
          filtered_path="$filtered_path:$entry"
        fi
      done

      if [ -n "$filtered_path" ]; then
        PATH="$filtered_path" command -v "$command_name" || true
      fi
    }

    shell_path="${SHELL:-}"
    if [ -z "$shell_path" ]; then
      shell_path="$(command -v zsh || command -v bash || command -v sh || true)"
    fi

    printf 'shell=%s\\n' "$shell_path"
    claude_path="$(resolve_real claude)"
    codex_path="$(resolve_real codex)"
    printf 'claude=%s\\n' "$claude_path"
    printf 'codex=%s\\n' "$codex_path"
    printf 'installed_shell=%s\\n' "$(cat "\(AgenTTYHostRuntime.shellRealpathRemotePath)" 2>/dev/null || true)"
    printf 'installed_claude=%s\\n' "$(cat "\(AgenTTYHostRuntime.claudeRealpathRemotePath)" 2>/dev/null || true)"
    printf 'installed_codex=%s\\n' "$(cat "\(AgenTTYHostRuntime.codexRealpathRemotePath)" 2>/dev/null || true)"

    if [ -z "$claude_path" ]; then
      rm -f "\(AgenTTYHostRuntime.claudeWrapperRemotePath)" "\(AgenTTYHostRuntime.claudeRealpathRemotePath)"
    fi
    if [ -z "$codex_path" ]; then
      rm -f "\(AgenTTYHostRuntime.codexWrapperRemotePath)" "\(AgenTTYHostRuntime.codexRealpathRemotePath)" \
        "\(AgenTTYHostRuntime.codexOriginalNotifyRemotePath)"
    elif [ "$payload_intact" = yes ] && "\(AgenTTYHostRuntime.notifyBinaryRemotePath)" preserve-codex-notify >/dev/null 2>&1; then
      printf 'codex_notify=preserved\\n'
    fi
    """

    private static func parseKeyValues(_ output: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            values[parts[0]] = parts[1]
        }
        return values
    }

    private static func presenceCheckScript(
        for requirements: [AgenTTYRemoteFileRequirement],
        keyPrefix: String
    ) -> String {
        requirements.enumerated().map { index, requirement in
            let testOperator = requirement.executable ? "-x" : "-f"
            return """
            if [ \(testOperator) "\(requirement.remotePath)" ]; then
              printf '\(keyPrefix)_\(index)=ok\\n'
            else
              printf '\(keyPrefix)_\(index)=missing\\n'
            fi
            """
        }.joined(separator: "\n")
    }

    static func writeRemoteFile(
        _ data: Data,
        remotePath: String,
        executable: Bool = false,
        ssh: SSHClientSession
    ) async throws {
        let expectedSHA256 = sha256Hex(data)
        guard case .failure = try await ssh.writeRemoteFile(
            data,
            remotePath: remotePath,
            executable: executable,
            expectedSHA256: expectedSHA256
        ).answered() else {
            return
        }

        EsmaLog.terminal.error(
            "host runtime remote write failed path=\(remotePath, privacy: .public) retrying=true"
        )

        guard case .success = try await ssh.writeRemoteFile(
            data,
            remotePath: remotePath,
            executable: executable,
            expectedSHA256: expectedSHA256
        ).answered() else {
            throw AgenTTYHostRuntimeProvisionError.remoteWriteFailed(remotePath)
        }

        EsmaLog.terminal.notice(
            "host runtime remote write recovered on retry path=\(remotePath, privacy: .public)"
        )
    }

    static func removeRemoteFiles(
        _ remotePaths: [String],
        ssh: SSHClientSession
    ) async throws {
        guard !remotePaths.isEmpty else { return }

        let command = """
        set -e
        rm -f \(remotePaths.joined(separator: " "))
        """
        _ = try await ssh.runCommand(command).get()
    }

    private static func syncAssetsIfNeeded(
        _ loadedAssets: AgenTTYLoadedHostRuntimeAssets,
        installed: AgenTTYInstalledHostRuntime,
        hostPlatform: AgenTTYRemoteHostPlatform,
        ssh: SSHClientSession
    ) async throws -> Bool {
        let group = loadedAssets.group
        let installedVersion = installed.assetsVersions[group]
        if installedVersion == loadedAssets.version,
           installed.hostPlatform == hostPlatform,
           installed.presentAssetGroups.contains(group) {
            EsmaLog.terminal.info("\(group.logLabel, privacy: .public) static assets already current")
            return true
        }

        EsmaLog.terminal.info(
            "\(group.logLabel, privacy: .public) provision start platform=\(hostPlatform.rawValue, privacy: .public) installed_assets_version=\(installedVersion ?? "none", privacy: .public) target_assets_version=\(loadedAssets.version, privacy: .public)"
        )
        for asset in loadedAssets.assets where asset.spec.wrappedCommand == nil {
            EsmaLog.terminal.info(
                "host runtime upload asset=\(asset.spec.remotePath, privacy: .public) bytes=\(asset.data.count)"
            )
            try await writeRemoteFile(
                asset.data,
                remotePath: asset.spec.remotePath,
                executable: asset.spec.executable,
                ssh: ssh
            )
        }
        try await writeRemoteFile(
            Data(loadedAssets.version.utf8),
            remotePath: group.versionRemotePath,
            ssh: ssh
        )
        try await writeRemoteFile(
            Data(hostPlatform.rawValue.utf8),
            remotePath: AgenTTYHostRuntime.hostPlatformRemotePath,
            ssh: ssh
        )
        return false
    }

    private static func syncRuntimePayloadIfNeeded(
        hostPlatform: AgenTTYRemoteHostPlatform,
        installed: AgenTTYInstalledHostRuntime,
        ssh: SSHClientSession
    ) async throws -> Bool {
        let buildFlavor = AgenTTYBuildFlavor.current()
        let resolvedArtifacts = try await artifactStore.resolvedArtifacts(
            for: hostPlatform,
            buildFlavor: buildFlavor
        )
        let integrityManifest = runtimePayloadIntegrityManifest(for: resolvedArtifacts)
        let resolvedMetadataMatchesInstalled =
            installed.payloadVersion == resolvedArtifacts.runtimeVersion &&
            installed.hostPlatform == hostPlatform
        if installed.isPayloadIntact, resolvedMetadataMatchesInstalled,
           try await remoteRuntimePayloadMatches(
               integrityManifest: integrityManifest,
               ssh: ssh
           ) {
            EsmaLog.terminal.info(
                "host runtime payload already current runtime_version=\(resolvedArtifacts.runtimeVersion, privacy: .public) platform=\(hostPlatform.rawValue, privacy: .public)"
            )
            return true
        }

        try await writeRemoteFile(
            resolvedArtifacts.tmuxData,
            remotePath: AgenTTYHostRuntime.tmuxBinaryRemotePath,
            executable: true,
            ssh: ssh
        )
        try await writeRemoteFile(
            resolvedArtifacts.notifyData,
            remotePath: AgenTTYHostRuntime.notifyBinaryRemotePath,
            executable: true,
            ssh: ssh
        )
        for terminfoEntry in resolvedArtifacts.terminfoEntries {
            try await writeRemoteFile(
                terminfoEntry.data,
                remotePath: AgenTTYHostRuntime.terminfoEntryRemotePath(
                    relativePath: terminfoEntry.relativePath
                ),
                ssh: ssh
            )
        }
        try await writeRemoteFile(
            Data(integrityManifest.utf8),
            remotePath: AgenTTYHostRuntime.runtimePayloadIntegrityRemotePath,
            ssh: ssh
        )
        try await writeRemoteFile(
            Data(resolvedArtifacts.runtimeVersion.utf8),
            remotePath: AgenTTYHostRuntime.binaryRuntimeVersionRemotePath,
            ssh: ssh
        )
        try await writeRemoteFile(
            Data(hostPlatform.rawValue.utf8),
            remotePath: AgenTTYHostRuntime.hostPlatformRemotePath,
            ssh: ssh
        )
        EsmaLog.terminal.info(
            "host runtime payload synced runtime_version=\(resolvedArtifacts.runtimeVersion, privacy: .public) platform=\(hostPlatform.rawValue, privacy: .public)"
        )
        return false
    }

    nonisolated static func runtimePayloadIntegrityManifest(
        for artifacts: AgenTTYResolvedHostRuntimeArtifacts
    ) -> String {
        var entries = [
            "\(artifacts.tmuxSHA256)  libexec/tmux",
            "\(artifacts.notifySHA256)  libexec/agentty-notify",
        ]
        entries.append(contentsOf: artifacts.terminfoEntries
            .sorted { $0.relativePath < $1.relativePath }
            .map { "\($0.sha256)  share/terminfo/\($0.relativePath)" })
        return entries.joined(separator: "\n")
    }

    private static func remoteRuntimePayloadMatches(
        integrityManifest: String,
        ssh: SSHClientSession
    ) async throws -> Bool {
        let expectedManifest = SSHClientSession.shellSingleQuoted(integrityManifest)
        let integrityCheck = runtimePayloadIntegrityCheckScript(
            successCommand: "true",
            failureCommand: "exit 1"
        )
        let command = """
        set -e
        expected_integrity_manifest=\(expectedManifest)
        actual_integrity_manifest="$(cat \"\(AgenTTYHostRuntime.runtimePayloadIntegrityRemotePath)\" 2>/dev/null || true)"
        [ "$actual_integrity_manifest" = "$expected_integrity_manifest" ]
        \(integrityCheck)
        """
        guard case .failure(let failure) = try await ssh.runCommand(command).answered() else {
            return true
        }
        EsmaLog.terminal.notice(
            "host runtime integrity probe failed; payload will be repaired error=\(failure.localizedDescription, privacy: .public)"
        )
        return false
    }

    private static func runtimePayloadIntegrityCheckScript(
        successCommand: String,
        failureCommand: String
    ) -> String {
        """
        verify_runtime_payload_integrity() {
          checksum_file="\(AgenTTYHostRuntime.runtimePayloadIntegrityRemotePath)"
          [ -f "$checksum_file" ] || return 1
          if command -v sha256sum >/dev/null 2>&1; then
            (cd "\(AgenTTYHostRuntime.rootRemotePath)" && sha256sum -c "$checksum_file" >/dev/null 2>&1)
          elif command -v shasum >/dev/null 2>&1; then
            (cd "\(AgenTTYHostRuntime.rootRemotePath)" && shasum -a 256 -c "$checksum_file" >/dev/null 2>&1)
          else
            return 1
          fi
        }
        if verify_runtime_payload_integrity; then
          \(successCommand)
        else
          \(failureCommand)
        fi
        """
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).lowercaseHexString
    }

    private static func syncWrapper(
        for command: AgenTTYWrappedCommand,
        data: Data,
        installed: AgenTTYInstalledHostRuntime,
        isCurrent: Bool,
        ssh: SSHClientSession
    ) async throws {
        guard let commandPath = installed.commandPaths[command] else {
            EsmaLog.terminal.info(
                "host agent integration unavailable command=\(command.rawValue, privacy: .public)"
            )
            return
        }

        if installed.recordedCommandPaths[command] != commandPath {
            try await writeRemoteFile(Data(commandPath.utf8), remotePath: command.realpathRemotePath, ssh: ssh)
        }
        if !isCurrent {
            try await writeRemoteFile(data, remotePath: command.wrapperRemotePath, executable: true, ssh: ssh)
        }
        EsmaLog.terminal.info(
            "host agent integration ready command=\(command.rawValue, privacy: .public) realpath=\(commandPath, privacy: .public)"
        )
    }
}

enum AgenTTYNotificationHostProvisioner {
    static func provision(
        ssh: SSHClientSession,
        relaySession: AgenTTYNotifyRelaySession
    ) async throws {
        try await AgenTTYHostRuntimeProvisioner.writeRemoteFile(
            try notifyConfigData(relaySession: relaySession),
            remotePath: AgenTTYHostRuntime.notifyConfigRemotePath,
            ssh: ssh
        )
        EsmaLog.terminal.info(
            "notifications host wrote notify.json expires_at=\(relaySession.expiresAtEpochSeconds)"
        )
    }

    private static func notifyConfigData(
        relaySession: AgenTTYNotifyRelaySession
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(
            AgenTTYRemoteNotifyConfig(
                url: AgenTTYRelayConfiguration.baseURL.absoluteString,
                relayToken: relaySession.relayToken,
                expiresAtEpochSeconds: Int64(relaySession.expiresAtEpochSeconds)
            )
        )
    }
}
