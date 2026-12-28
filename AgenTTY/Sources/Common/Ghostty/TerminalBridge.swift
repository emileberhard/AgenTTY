import Foundation
import GhosttyKit
import NIOCore
import NIOSSH
import OSLog
import Synchronization
import UserNotifications
import UIKit

@MainActor
enum TerminalShellSwipeDirection {
    case forward
    case backward
}

nonisolated enum AgenTTYHostConnectionPhase: Sendable {
    case disconnected
    case connecting
    case connected

    /// Single gate for host-dependent UI affordances (shell swipes, the
    /// spacebar quick switcher, new-shell creation). Anything that needs a live
    /// transport reads this instead of checking phases ad hoc.
    var allowsHostInteraction: Bool {
        self == .connected
    }
}

nonisolated enum AgenTTYNotificationIssue: Equatable, Sendable {
    case permissionDenied
    case hostSetupFailed
}

enum SyntheticFocusRefreshReason {
    case themeChange
    case didBecomeActive
}

private struct AgenTTYAnalyticsSSHSession {
    let sessionID: String
    let hostID: UUID
    let startedAt: Date
    let authMode: AgenTTYAnalyticsSSHAuthMode
    var wasReady = false
    var inputEventCount = 0
}

private struct AgenTTYPendingShortcutShellCommand: Sendable {
    let requestID: UUID
    let hostID: UUID
    let command: String
    let completion: @MainActor @Sendable (Bool) -> Void
}

/// Writes to the Ghostty surface from its own serial queue.
/// CRITICAL: write_pty_output must NOT be called from main thread because it can
/// block waiting for surface mailbox space, and the main thread is the consumer
/// of that mailbox — calling from main = self-deadlock.
nonisolated private final class TerminalOutput: Sendable {
    private struct Inbound {
        var generation = 0
        var isAccepting = false
        var notifiesSwipe = false
    }

    private let inbound = Mutex(Inbound())
    private let surfaceBits: UInt
    private let queue = DispatchQueue(label: "dev.tuist.agentty.terminal-io", qos: .userInteractive)

    init(surfaceBits: UInt) {
        self.surfaceBits = surfaceBits
    }

    func acceptInbound(generation: Int) {
        inbound.withLock {
            $0.generation = generation
            $0.isAccepting = true
        }
    }

    func rejectInbound() {
        inbound.withLock {
            $0.isAccepting = false
            $0.notifiesSwipe = false
        }
    }

    func setSwipeNotifyActive(_ isActive: Bool) {
        inbound.withLock { $0.notifiesSwipe = isActive }
    }

    func receive(_ data: Data, generation: Int, swipeDataDidArrive: () -> Void) {
        let state = inbound.withLock { $0 }
        guard state.isAccepting, state.generation == generation else { return }
        write(data)
        if state.notifiesSwipe {
            swipeDataDidArrive()
        }
    }

    func write(_ data: Data) {
        queue.async { [surfaceBits] in
            guard let surface = unsafe UnsafeMutableRawPointer(bitPattern: surfaceBits) else { return }
            unsafe data.withUnsafeBytes { rawBuffer in
                guard let base = unsafe rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                // Ghostty's processOutput path already schedules coalesced renderer wakeups.
                // Avoid per-chunk forced draws here to prevent extra CPU/GPU churn.
                unsafe ghostty_surface_write_pty_output(surface, base, UInt(data.count))
            }
        }
    }
}

@safe
@MainActor
final class TerminalBridge {
    private let runtime: GhosttyRuntime
    private let surface: ghostty_surface_t
    private let keyStore: AgenTTYSSHKeyStore
    private let passwordStore: AgenTTYSSHPasswordStore
    private let hostStore: AgenTTYHostStore
    private let trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    private let analyticsClient: AgenTTYAnalyticsClient
    private var ssh: SSHClientSession?
    private var connectPreflightTask: Task<Void, Never>?
    private var reconnectWorkItem: DispatchWorkItem?
    private var notificationsProvisionTask: Task<Void, Never>?
    private var notificationsRefreshTask: Task<Void, Never>?
    private var relayConnectorMaintenanceTask: Task<Void, Never>?
    private var backgroundWarmHoldTask: UIBackgroundTaskIdentifier = .invalid
    private var reconnectAttempt = 0
    private var reconnectRetryDeadline: Date?
    private let reconnectScreen = TerminalReconnectScreenPresenter()
    private var connectionGeneration = 0
    private var activeHost: AgenTTYHost?
    private var activeConnectionTarget: AgenTTYConnectionTarget?
    private var relayBridge: AgenTTYRelayBridge?
    private var activeRouteMode: AgenTTYResolvedConnectionRouteMode?
    private let connectionSignposter = OSSignposter(
        subsystem: "dev.tuist.agentty",
        category: .pointsOfInterest
    )
    private var connectionSignpost: (
        id: OSSignpostID,
        state: OSSignpostIntervalState,
        startedAtNanoseconds: UInt64
    )?
    private let networkPathObserver = AgenTTYNetworkPathObserver()
    private var lastRetryFailure: AgenTTYSSHRetryFailure?
    private var connectionProgress: SSHClientSession.Progress?
    private var livenessTask: Task<Void, Never>?
    private var deadPathTask: Task<Void, Never>?
    private var notificationPermissionDenied = false
    private var notificationHostSetupFailed = false
    private var preReadyFailureCircuitBreaker = AgenTTYPreReadyFailureCircuitBreaker()
    private var hasNoHosts = false
    private var isApplicationActive = true
    private var pendingStatusLines: [String] = []
    private var renderedOnboardingSize: TerminalWindowSize?
    private var latestWindowSize: TerminalWindowSize?
    private var syntheticFocusRefreshRenderGeneration: UInt = 0
    private var isDirectionalPadCursorStyleActive = false
    static let maxTmuxShellCount = 10
    private var shellSelectionRevision = 0
    private var tmuxShellSwipeInFlight: Bool { !queuedTmuxShellSwipes.isEmpty }
    private var queuedTmuxShellSwipes: [TerminalShellSwipeDirection] = []
    private var pendingShortcutShellCommands: [AgenTTYPendingShortcutShellCommand] = []
    private var shortcutShellCommandExecution: AgenTTYPendingShortcutShellCommand?
    private var shellPollWorkItem: DispatchWorkItem?
    private var shellImmediatePollWorkItems: [DispatchWorkItem] = []
    private let initialShellPollDelay: TimeInterval = 0.5
    private let shellPollInterval: TimeInterval = 1.0
    // Interactive tmux commands (polls, swipes, window selection) fail fast so a
    // silently dead transport escalates to a liveness probe within seconds; the
    // 20s one-off exec default would keep the UI pretending it is connected.
    private let interactiveTmuxCommandTimeout: TimeAmount = .seconds(5)
    // While backgrounded the indicators are invisible; slow polling doubles as a
    // lightweight keepalive without burning radio at the foreground cadence.
    private let backgroundShellPollInterval: TimeInterval = 15.0
    private let syntheticFocusRefreshFollowUpRenderDelay: TimeInterval = 0.08
    private let notificationsRefreshLeadTime: TimeInterval = 6 * 60 * 60
    private let minimumNotificationsRefreshDelay: TimeInterval = 60
    private let shellTitlePollCadence = 4
    private var shellPollTicksSinceTitleTracking = 0
    private let minimumShellTitleCharacterLimit = 12
    private let maximumShellTitleCharacterLimit = 120
    private var shellTitleCharacterLimit = 40
    private let shellTitleGenerationModel = "gemini-3.1-flash-lite"
    private let shellTitleAIEnabled = AgenTTYFeatureFlags.shellTitleAIEnabled
    private let shellTitlePersistenceDebounce: TimeInterval = 0.75
    private var shellTitlePersistWorkItem: DispatchWorkItem?
    private var shellTitleGenerationTasksByIdentity: [ShellTitleIdentity: Task<Void, Never>] = [:]
    private var shellTitleStatesByIdentity: [ShellTitleIdentity: ShellTitleState] = ShellTitlePersistence.loadStates()
    private var shellTitleObservationsByWindowID: [Int: ShellTitleObservation] = [:]
    private var lastPublishedShellStateSignature: ShellStateSignature?
    private let shellContextBranchRefreshInterval: TimeInterval = 3
    private var shellContextBranchByWorkingDirectory: [String: String] = [:]
    private var shellContextLastLookupDateByWorkingDirectory: [String: Date] = [:]
    private var shellContextBranchLookupInFlight: String?
    private var lastPublishedActiveShellContextSignature: ActiveShellContextSignature?
    private let terminalOutput: TerminalOutput
    var shellStateDidChange: ((_ activePosition: Int, _ windowIds: [Int]) -> Void)?
    var shellTitleDidChange: ((_ windowID: Int, _ title: String) -> Void)?
    var shellWorkingDirectoryDidChange: ((_ windowID: Int, _ workingDirectoryPath: String) -> Void)?
    var activeShellContextDidChange: ((_ windowID: Int, _ workingDirectoryPath: String, _ branchName: String?) -> Void)?
    var terminalDataDidUpdate: (() -> Void)?
    var tmuxShellSwipesDidEnd: (() -> Void)?
    var hostConnectionPhaseDidChange: ((_ phase: AgenTTYHostConnectionPhase) -> Void)?
    var hostConnectionMethodDidChange: ((_ method: AgenTTYHostConnectionMethod?) -> Void)?
    var connectionRecoveryRequestDidChange: ((_ request: AgenTTYConnectionRecoveryRequest?) -> Void)?
    var notificationIssueDidChange: ((_ issue: AgenTTYNotificationIssue?) -> Void)?
    private var apnsTokenDidChangeObserver: NSObjectProtocol?
    private var analyticsSSHSession: AgenTTYAnalyticsSSHSession?
    private(set) var hostConnectionPhase: AgenTTYHostConnectionPhase = .disconnected
    private(set) var hostConnectionMethod: AgenTTYHostConnectionMethod?
    private(set) var connectionRecoveryRequest: AgenTTYConnectionRecoveryRequest?
    private(set) var notificationIssue: AgenTTYNotificationIssue?

    init(
        runtime: GhosttyRuntime,
        surface: ghostty_surface_t,
        keyStore: AgenTTYSSHKeyStore,
        passwordStore: AgenTTYSSHPasswordStore,
        hostStore: AgenTTYHostStore,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
        analyticsClient: AgenTTYAnalyticsClient
    ) {
        self.runtime = runtime
        unsafe self.surface = surface
        self.keyStore = keyStore
        self.passwordStore = passwordStore
        self.hostStore = hostStore
        self.trustedHostKeyStore = trustedHostKeyStore
        self.analyticsClient = analyticsClient
        terminalOutput = TerminalOutput(surfaceBits: UInt(bitPattern: surface))
        reconnectScreen.writeOutput = { [terminalOutput] data in
            terminalOutput.write(data)
        }
        apnsTokenDidChangeObserver = NotificationCenter.default.addObserver(
            forName: .agenttyAPNsTokenDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleNotificationsProvisioning(generation: self.connectionGeneration)
            }
        }
        networkPathObserver.pathDidChange = { [weak self] isSatisfied in
            self?.handleNetworkPathChange(isSatisfied: isSatisfied)
        }
        networkPathObserver.start()
    }

    isolated deinit {
        networkPathObserver.stop()
        reconnectScreen.invalidate()
        cancelReconnect()
        if let apnsTokenDidChangeObserver {
            NotificationCenter.default.removeObserver(apnsTokenDidChangeObserver)
        }
        shellTitlePersistWorkItem?.cancel()
        persistShellTitleStates()
        clearTransportState()
        endBackgroundWarmHoldIfNeeded(reason: "bridge_deinit")
    }

    func updateWindowSize(_ size: TerminalWindowSize) {
        let isFirstSize = latestWindowSize == nil
        latestWindowSize = size
        ssh?.updateWindowSize(size)
        if isFirstSize {
            let queuedLines = pendingStatusLines
            pendingStatusLines = []
            for line in queuedLines {
                emitStatusLine(line)
            }
        }
        renderNoHostsOnboardingIfNeeded()
        refreshReconnectScreen()
        if ssh == nil {
            maybeStartSSHConnection(reason: "terminal size changed")
        }
        unsafe runtime.render(surface: surface)
    }

    func setActiveHost(_ host: AgenTTYHost?) {
        discardPendingShortcutShellCommands(notFor: host?.id)
        let nextTarget = host?.connectionTarget
        if let currentTarget = activeConnectionTarget,
           let nextTarget,
           shouldAdoptConnectionTargetWithoutReconnect(current: currentTarget, next: nextTarget) {
            activeHost = host
            activeConnectionTarget = nextTarget
            return
        }
        guard nextTarget != activeConnectionTarget else {
            activeHost = host
            if nextTarget == nil {
                clearConnectionRecoveryRequest()
                preReadyFailureCircuitBreaker.reset()
                setHostConnectionPhase(.disconnected)
                renderNoHostsOnboardingIfNeeded()
            }
            return
        }

        activeHost = host
        activeConnectionTarget = nextTarget
        lastRetryFailure = nil
        connectionProgress = nil
        notificationHostSetupFailed = false
        updateNotificationIssue()
        reconnectAttempt = 0
        reconnectRetryDeadline = nil
        preReadyFailureCircuitBreaker.reset()
        clearConnectionRecoveryRequest()
        setHostConnectionMethod(nil)
        cancelReconnect()

        guard nextTarget != nil else {
            setHostConnectionPhase(.disconnected)
            closeAndClearSSH()
            if hasNoHosts {
                renderNoHostsOnboardingIfNeeded()
            } else {
                emitStatusLine("[agentty] no active host selected")
            }
            return
        }

        setHostConnectionPhase(.connecting)
        maybeStartSSHConnection(reason: "active host changed")
    }

    func setHostAvailability(hasNoHosts: Bool) {
        guard self.hasNoHosts != hasNoHosts else { return }
        self.hasNoHosts = hasNoHosts
        renderedOnboardingSize = nil

        if hasNoHosts {
            refreshReconnectScreen()
            renderNoHostsOnboardingIfNeeded()
        } else if activeConnectionTarget == nil {
            emitStatusLine("[agentty] no active host selected")
        }
    }

    func sendRawBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        analyticsSSHSession?.inputEventCount += 1
        #if DEBUG
        if let size = latestWindowSize,
           let drawn = CaptureFixture.terminalDrewOutput(reporting: data, columns: size.columns, rows: size.rows) {
            if !drawn {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                    self?.maybeStartSSHConnection(reason: "capture drew in a stale grid")
                }
            }
            return
        }
        #endif
        ssh?.send(data)
        scheduleImmediateShellPollingIfNeeded(for: data)
    }

    func setDirectionalPadCursorStyle(active: Bool) {
        guard active != isDirectionalPadCursorStyleActive else { return }
        isDirectionalPadCursorStyleActive = active
        // DECSCUSR (CSI Ps SP q): 2 = steady block, 5 = blinking bar.
        terminalOutput.write(Data((active ? "\u{1B}[2 q" : "\u{1B}[5 q").utf8))
    }

    func sendSyntheticTerminalFocusRefresh(reason: SyntheticFocusRefreshReason) {
        if reason == .didBecomeActive {
            emitSyntheticFocusPulse()
        }
        performSyntheticFocusRefreshPass(reason: reason)

        syntheticFocusRefreshRenderGeneration &+= 1
        let generation = syntheticFocusRefreshRenderGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + syntheticFocusRefreshFollowUpRenderDelay) { [weak self] in
            guard let self, self.syntheticFocusRefreshRenderGeneration == generation else { return }
            self.performSyntheticFocusRefreshPass(reason: reason)
        }
    }

    func setShellTitleCharacterLimit(_ maxCharacters: Int) {
        let normalizedLimit = min(
            max(maxCharacters, minimumShellTitleCharacterLimit),
            maximumShellTitleCharacterLimit
        )
        guard normalizedLimit != shellTitleCharacterLimit else { return }
        shellTitleCharacterLimit = normalizedLimit
        trimPersistedShellTitles(to: normalizedLimit)
    }

    var dictationDestination: DictationDestination? {
        guard hostConnectionPhase.allowsHostInteraction, !tmuxShellSwipeInFlight, let ssh else { return nil }
        let expectedID = lastPublishedShellStateSignature?.activePaneID
        let timeout = interactiveTmuxCommandTimeout
        let selectionRevision = shellSelectionRevision
        let lookup = Task<SSHClientSession.TerminalPane?, Never> { [weak self] in
            guard case .success(let output) = await ssh.runCommand(SSHClientSession.TerminalPane.lookup, timeout: timeout),
                  let self, !self.tmuxShellSwipeInFlight, self.shellSelectionRevision == selectionRevision,
                  let pane = SSHClientSession.TerminalPane(output),
                  expectedID == nil || expectedID == pane.id else { return nil }
            return pane
        }
        return DictationDestination(bridge: self, generation: connectionGeneration, lookup: lookup)
    }

    @MainActor
    struct DictationDestination {
        fileprivate weak var bridge: TerminalBridge?
        fileprivate let generation: Int
        fileprivate let lookup: Task<SSHClientSession.TerminalPane?, Never>

        private func resolve() async -> (SSHClientSession, SSHClientSession.TerminalPane)? {
            guard let pane = await lookup.value, let bridge, bridge.connectionGeneration == generation,
                  bridge.hostConnectionPhase.allowsHostInteraction, !bridge.tmuxShellSwipeInFlight,
                  let ssh = bridge.ssh else { return nil }
            if let activeID = bridge.lastPublishedShellStateSignature?.activePaneID, activeID != pane.id { return nil }
            return (ssh, pane)
        }

        func captureContext(maxLines: Int) async -> String? {
            guard let (ssh, pane) = await resolve() else { return nil }
            let command = """
            \(pane.check)
            \(AgenTTYHostRuntime.tmuxWrapperShellLiteral) capture-pane -p -J -t %\(pane.id) -S -\(maxLines)
            """
            guard case .success(let output) = await ssh.runCommand(command) else { return nil }
            return output
        }

        func insert(_ text: String) async -> Bool {
            guard let (ssh, pane) = await resolve() else { return false }
            let command = SSHClientSession.tmuxPasteCommand(for: text, target: .activePane(pane))
            if case .success = await ssh.runCommand(command) { return true }
            return false
        }
    }

    func pasteClipboard(
        fallbackBytes: [UInt8],
        payload loadPayload: @escaping @MainActor () async -> TerminalClipboardPastePayload?
    ) {
        guard let ssh else {
            EsmaLog.terminal.error("clipboard paste failed: ssh unavailable")
            return
        }

        let selectionRevision = shellSelectionRevision
        let attachmentTarget = attachmentPasteTarget(over: ssh)
        Task { [weak self] in
            let payload = await loadPayload()
            guard let self, self.ssh === ssh else { return }

            switch payload {
            case .images(let imagePayloads) where !imagePayloads.isEmpty:
                insertClipboardImages(imagePayloads, into: attachmentTarget, over: ssh, fallbackBytes: fallbackBytes)
            case .files(let fileProviders) where !fileProviders.isEmpty:
                insertClipboardFiles(fileProviders, into: attachmentTarget, over: ssh, fallbackBytes: fallbackBytes)
            case .text(let text) where !text.isEmpty:
                guard shellSelectionRevision == selectionRevision else {
                    EsmaLog.terminal.notice("clipboard text discarded: shell changed while it loaded")
                    return
                }
                if !(await paste(text, into: .session, over: ssh)) {
                    sendFallbackBytes(fallbackBytes, for: ssh)
                }
            default:
                sendFallbackBytes(fallbackBytes, for: ssh)
            }
        }
    }

    private func attachmentPasteTarget(over ssh: SSHClientSession) -> Task<SSHClientSession.PasteTarget?, Never> {
        guard !tmuxShellSwipeInFlight else { return Task { .session } }
        let timeout = interactiveTmuxCommandTimeout
        return Task {
            guard case .success(let output) = await ssh.runCommand(SSHClientSession.TerminalPane.lookup, timeout: timeout),
                  let pane = SSHClientSession.TerminalPane(output) else { return nil }
            return .pane(pane)
        }
    }

    private func paste(
        _ text: String,
        into target: SSHClientSession.PasteTarget,
        over ssh: SSHClientSession
    ) async -> Bool {
        if case .success = await ssh.runCommand(SSHClientSession.tmuxPasteCommand(for: text, target: target)) {
            return true
        }
        return false
    }

    private static let maximumConcurrentClipboardImageUploads = 2
    // Pace multi-image path pastes so terminal clients that collapse rapid
    // successive paste events still treat each remote path as a separate image.
    private static let clipboardImagePasteEventDelay: Duration = .milliseconds(500)

    private func insertClipboardImages(
        _ imagePayloads: [TerminalClipboardImagePayload],
        into target: Task<SSHClientSession.PasteTarget?, Never>,
        over ssh: SSHClientSession,
        fallbackBytes: [UInt8]
    ) {
        var uploads: [Task<String?, Never>] = []
        for payload in imagePayloads {
            let slot = uploads.count - Self.maximumConcurrentClipboardImageUploads
            let earlierUpload = slot >= 0 ? uploads[slot] : nil
            let remotePath = Self.remoteClipboardImagePath(preferredExtension: payload.preferredExtension)
            uploads.append(Task {
                _ = await earlierUpload?.value
                let result = await ssh.writeRemoteFile(payload.data, remotePath: remotePath, executable: false)
                guard case .success = result else { return nil }
                return remotePath
            })
        }

        Task { [weak self] in
            var pastedCount = 0
            for upload in uploads {
                guard let remotePath = await upload.value else { continue }
                if pastedCount > 0 {
                    try? await Task.sleep(for: Self.clipboardImagePasteEventDelay)
                }
                guard let self, self.ssh === ssh, let destination = await target.value,
                      await paste(remotePath, into: destination, over: ssh) else { continue }
                pastedCount += 1
            }
            EsmaLog.terminal.info("clipboard images pasted=\(pastedCount) failed=\(uploads.count - pastedCount)")
            if pastedCount == 0 {
                self?.sendFallbackBytes(fallbackBytes, for: ssh)
            }
        }
    }

    private func insertClipboardFiles(
        _ fileProviders: [any TerminalClipboardItemProvider],
        into target: Task<SSHClientSession.PasteTarget?, Never>,
        over ssh: SSHClientSession,
        fallbackBytes: [UInt8]
    ) {
        Task { [weak self] in
            var remotePaths: [String] = []
            for fileProvider in fileProviders {
                guard let payload = await fileProvider.loadFilePayload() else { continue }
                defer { TerminalClipboard.removeTemporaryFile(at: payload.localFileURL) }
                guard self?.ssh === ssh else { return }
                let didUpload = await ssh.writeRemoteFile(
                    from: payload.localFileURL,
                    remotePath: payload.remotePath,
                    executable: false
                )
                guard self?.ssh === ssh else { return }
                if didUpload {
                    remotePaths.append(payload.remotePath)
                }
            }
            guard let self else { return }
            guard !remotePaths.isEmpty,
                  let target = await target.value,
                  await paste(remotePaths.joined(separator: " "), into: target, over: ssh) else {
                EsmaLog.terminal.error(
                    "clipboard file batch paste failed uploaded=\(remotePaths.count) failed=\(fileProviders.count - remotePaths.count)"
                )
                sendFallbackBytes(fallbackBytes, for: ssh)
                return
            }
            EsmaLog.terminal.info(
                "clipboard file batch pasted uploaded=\(remotePaths.count) failed=\(fileProviders.count - remotePaths.count)"
            )
        }
    }

    @discardableResult
    func navigateTmuxShell(_ direction: TerminalShellSwipeDirection) -> Bool {
        guard let ssh else {
            EsmaLog.terminal.error("cannot swipe tmux shells: ssh unavailable")
            return false
        }

        queuedTmuxShellSwipes.append(direction)
        if queuedTmuxShellSwipes.count == 1 {
            terminalOutput.setSwipeNotifyActive(true)
            sendTmuxShellSwipe(direction, using: ssh)
        }
        return true
    }

    private func sendTmuxShellSwipe(_ direction: TerminalShellSwipeDirection, using ssh: SSHClientSession) {
        let command = Self.tmuxShellSwipeCommand(
            direction: direction,
            reuseRightmostWorkingDirectory: NewShellWorkingDirectorySetting.persistedValue()
        )

        let timeout = interactiveTmuxCommandTimeout
        Task { [weak self] in
            let result = await ssh.runCommand(command, timeout: timeout)
            guard let self, self.ssh === ssh else { return }
            self.handleTmuxShellSwipeCommandResult(direction: direction, result: result)
        }
    }

    private func finishTmuxShellSwipe(shouldPollShellState: Bool) {
        queuedTmuxShellSwipes.removeFirst()
        if let next = queuedTmuxShellSwipes.first, let ssh {
            sendTmuxShellSwipe(next, using: ssh)
            return
        }
        shellSelectionRevision &+= 1
        terminalOutput.setSwipeNotifyActive(false)
        tmuxShellSwipesDidEnd?()
        if shouldPollShellState {
            pollShellState(tracksTitles: false)
        }
    }

    private func maybeStartSSHConnection(reason: String) {
        guard activeConnectionTarget != nil else { return }
        guard latestWindowSize != nil else {
            EsmaLog.terminal.info("deferring ssh connect until terminal size is available reason=\(reason, privacy: .public)")
            emitStatusLine("[agentty] waiting for terminal size before ssh connect...")
            return
        }
        #if DEBUG
        if let size = latestWindowSize,
           let output = CaptureFixture.terminalOutput(for: activeHost, columns: size.columns, rows: size.rows) {
            setHostConnectionPhase(.connected)
            CaptureFixture.redrawTerminal = { [weak self] in
                self?.maybeStartSSHConnection(reason: "capture redraw")
            }
            terminalOutput.write(Data(output.utf8))
            return
        }
        #endif
        startSSHConnection(reason: reason, localCloseReason: "local_close")
    }

    private func startSSHConnection(reason: String, localCloseReason: String) {
        guard let connectionTarget = activeConnectionTarget, let activeHost else { return }
        guard let latestWindowSize else {
            preconditionFailure("terminal size must be known before starting SSH connection")
        }

        cancelReconnect()
        connectionGeneration += 1
        let generation = connectionGeneration

        closeAndClearSSH(localCloseReason: localCloseReason)
        reconnectRetryDeadline = nil
        clearConnectionRecoveryRequest()
        setHostConnectionPhase(.connecting)
        // The phase may already have been `.connecting` through backoff, so the
        // screen still needs to learn that the countdown is over.
        refreshReconnectScreen()
        beginConnectionDiagnostics(reason: reason)

        emitStatusLine(
            "[agentty] connecting to \(connectionTarget.username)@\(connectionTarget.host):\(connectionTarget.port) (tmux: \(AgenTTYConnection.tmuxSessionName))..."
        )
        EsmaLog.terminal.info(
            "starting ssh generation=\(generation) reason=\(reason, privacy: .public) host=\(connectionTarget.host, privacy: .public)"
        )

        connectPreflightTask = Task { [weak self] in
            guard let self else { return }

            do {
                let userAuthentication = try await self.keyStore.userAuthentication(
                    for: connectionTarget,
                    passwordStore: self.passwordStore
                )
                let resolvedRoute = try await AgenTTYConnectionRouteResolver.resolve(for: activeHost)
                try Task.checkCancellation()

                guard self.connectionGeneration == generation,
                      self.activeConnectionTarget == connectionTarget else {
                    resolvedRoute.bridge?.close()
                    return
                }

                self.relayBridge = resolvedRoute.bridge
                self.activeRouteMode = resolvedRoute.mode
                self.recordResolvedRoute()
                switch resolvedRoute.mode {
                case .relay:
                    self.setHostConnectionMethod(.relay)
                    self.emitStatusLine("[agentty] direct path unavailable; using secure relay")
                case .direct:
                    // Do not hold up SSH on hostname classification. The saved
                    // address gives us an immediate best answer; refine it in
                    // parallel after the real connection has started.
                    self.setHostConnectionMethod(.directMethod(for: activeHost))
                }
                self.startSSHSession(
                    connectionTarget: resolvedRoute.connectionTarget,
                    userAuthentication: userAuthentication,
                    windowSize: latestWindowSize,
                    generation: generation
                )
                if resolvedRoute.mode == .direct,
                   let refinedDirectMethod = await AgenTTYHostConnectionMethodResolver.resolveDirectMethod(
                       for: activeHost
                   ),
                   !Task.isCancelled,
                   self.connectionGeneration == generation,
                   self.activeRouteMode == .direct {
                    self.setHostConnectionMethod(refinedDirectMethod)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.connectionGeneration == generation else { return }
                let outcome = SSHClientSession.preflightFailureOutcome(for: error)
                self.handleDisconnect(outcome: outcome, generation: generation, connectionTarget: connectionTarget)
            }
        }
    }

    private func handleNetworkPathChange(isSatisfied: Bool) {
        AgenTTYConnectionRouteResolver.invalidateRouteMemory()
        refreshReconnectScreen()
        guard activeConnectionTarget != nil, isSatisfied else { return }

        if reconnectWorkItem != nil, isApplicationActive {
            EsmaLog.terminal.info("network path changed; firing pending reconnect immediately")
            reconnectAttempt = 0
            maybeStartSSHConnection(reason: "network path changed")
            return
        }

        if hostConnectionPhase == .connected {
            verifyTransportLiveness(.path)
        }
    }

    /// Probes the live transport end-to-end and reconnects when it is silently
    /// dead (typical after Wi-Fi <-> cellular transitions: the socket buffers
    /// writes for minutes before TCP gives up while the UI looks connected).
    private func verifyTransportLiveness(_ trigger: SSHLivenessTrigger) {
        guard let ssh, hostConnectionPhase == .connected, livenessTask == nil else { return }
        let generation = connectionGeneration
        let baseline = ssh.inboundReadCount
        let start = DispatchTime.now().uptimeNanoseconds
        livenessTask = Task { [weak self] in
            if trigger == .foreground {
                try? await Task.sleep(for: .seconds(2))
            }
            guard let check = await SSHLivenessCheck.run(
                receivedData: { ssh.inboundReadCount != baseline },
                probe: { await ssh.runLivenessProbe() }
            ), !Task.isCancelled, let self, self.connectionGeneration == generation, self.ssh === ssh else { return }
            self.livenessTask = nil
            let elapsed = EsmaDiagnostics.elapsedMilliseconds(since: start)
            let inbound = ssh.inboundReadCount != baseline
            EsmaLog.terminal.info(
                "liveness trigger=\(trigger.rawValue, privacy: .public) generation=\(generation) route=\(self.routeDescription, privacy: .public) attempts=\(check.attempts) elapsed_ms=\(elapsed) inbound=\(inbound) outcome=\(check.outcome.rawValue, privacy: .public)"
            )
            guard check.outcome == .failed, !inbound else { return }
            self.reconnectUnresponsiveTransport(trigger)
        }

        guard activeRouteMode == .direct, let connectionTarget = activeConnectionTarget else { return }
        deadPathTask?.cancel()
        deadPathTask = Task { [weak self] in
            let isDead = await SSHDeadPathCheck.waitUntilDead(
                receivedData: { ssh.inboundReadCount != baseline },
                sample: { await ssh.deadPathSample() },
                connectTime: {
                    let connectStart = ContinuousClock.now
                    let result: Void? = try? await AgenTTYHostReachabilityProbe.verifyReachable(
                        host: connectionTarget.host,
                        port: connectionTarget.port,
                        timeoutSeconds: 2
                    )
                    return result.map { ContinuousClock.now - connectStart }
                }
            )
            guard isDead, !Task.isCancelled, let self, self.connectionGeneration == generation, self.ssh === ssh else { return }
            let elapsed = EsmaDiagnostics.elapsedMilliseconds(since: start)
            EsmaLog.terminal.info(
                "dead path trigger=\(trigger.rawValue, privacy: .public) generation=\(generation) elapsed_ms=\(elapsed)"
            )
            self.reconnectUnresponsiveTransport(trigger)
        }
    }

    private func reconnectUnresponsiveTransport(_ trigger: SSHLivenessTrigger) {
        emitStatusLine("[agentty] connection unresponsive; reconnecting...")
        reconnectAttempt = 0
        let reason = "liveness_probe_failed:\(trigger.rawValue)"
        startSSHConnection(reason: reason, localCloseReason: reason)
    }

    private func startSSHSession(
        connectionTarget: AgenTTYConnectionTarget,
        userAuthentication: AgenTTYSSHUserAuthentication,
        windowSize: TerminalWindowSize,
        generation: Int
    ) {
        analyticsSSHSession = AgenTTYAnalyticsSSHSession(
            sessionID: UUID().uuidString.lowercased(),
            hostID: connectionTarget.hostID,
            startedAt: Date(),
            authMode: Self.analyticsAuthMode(for: connectionTarget.authentication)
        )
        terminalOutput.acceptInbound(generation: generation)
        let session = SSHClientSession(
            connectionTarget: connectionTarget,
            userAuthentication: userAuthentication,
            trustedHostKeyStore: trustedHostKeyStore,
            preShellProvisioner: { [weak self] ssh in
                guard let self else { return }
                try await self.runPasswordBootstrapIfNeeded(
                    ssh: ssh,
                    connectionTarget: connectionTarget,
                    generation: generation
                )
                try await AgenTTYHostRuntimeProvisioner.prepareBaseRuntime(ssh: ssh)
            },
            progressHandler: { [weak self] progress in
                DispatchQueue.main.async {
                    guard let self, self.connectionGeneration == generation else { return }
                    self.connectionProgress = progress
                    self.refreshReconnectScreen()
                }
            },
            outputHandler: { [weak self, terminalOutput] data in
                terminalOutput.receive(data, generation: generation) {
                    DispatchQueue.main.async {
                        self?.terminalDataDidUpdate?()
                    }
                }
            },
            readyHandler: { [weak self] in
                DispatchQueue.main.async {
                    self?.handleReady(generation: generation)
                }
            },
            disconnectHandler: { [weak self] outcome in
                DispatchQueue.main.async {
                    self?.handleDisconnect(
                        outcome: outcome,
                        generation: generation,
                        connectionTarget: connectionTarget
                    )
                }
            }
        )
        ssh = session
        session.updateWindowSize(windowSize)
        session.connect()
    }

    private func handleReady(generation: Int) {
        guard connectionGeneration == generation else { return }
        reconnectAttempt = 0
        lastRetryFailure = nil
        connectionProgress = nil
        preReadyFailureCircuitBreaker.reset()
        if activeRouteMode == .direct, let hostID = activeConnectionTarget?.hostID {
            AgenTTYConnectionRouteResolver.recordDirectRouteSuccess(for: hostID)
        }
        clearConnectionRecoveryRequest()
        lastPublishedShellStateSignature = nil
        lastPublishedActiveShellContextSignature = nil
        setHostConnectionPhase(.connected)
        analyticsSSHSession?.wasReady = true
        emitStatusLine("[agentty] ssh connected (tmux session: \(AgenTTYConnection.tmuxSessionName))")
        EsmaLog.terminal.info("ssh generation=\(generation) connected")
        let diagnosticData = connectionDiagnosticData()
        endConnectionDiagnostics(outcome: "ready")
        AgenTTYSentryService.addBreadcrumb(
            message: "SSH connection ready",
            category: "ssh.connection",
            level: "info",
            data: diagnosticData
        )
        startShellPolling()
        processPendingShortcutShellCommands()
        scheduleNotificationsProvisioning(generation: generation)
        scheduleRelayConnectorMaintenance(generation: generation)
    }

    private func scheduleRelayConnectorMaintenance(generation: Int) {
        relayConnectorMaintenanceTask?.cancel()
        relayConnectorMaintenanceTask = nil
        // Only the main flavor owns immutable, release-matched connector
        // upgrades. Dev/exp follow the mutable latest runtime channel and must
        // not make a shared host oscillate between development and release
        // binaries when both apps are used.
        guard AgenTTYBuildFlavor.current() == .main,
              activeRouteMode == .direct,
              activeHost?.connectionRoutePolicy == .directThenRelay,
              activeHost?.relayHostID?.isEmpty == false,
              let ssh else { return }

        relayConnectorMaintenanceTask = Task { [weak self] in
            do {
                let updated = try await AgenTTYHostRuntimeProvisioner.refreshRelayConnectorIfNeeded(
                    ssh: ssh
                )
                guard let self,
                      !Task.isCancelled,
                      self.connectionGeneration == generation,
                      self.activeRouteMode == .direct else { return }
                if updated {
                    AgenTTYSentryService.addBreadcrumb(
                        message: "Relay connector refreshed",
                        category: "ssh.relay_connector",
                        level: "info",
                        data: ["generation": String(generation)]
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.connectionGeneration == generation else { return }
                EsmaLog.terminal.error(
                    "relay connector maintenance failed generation=\(generation) error=\(String(describing: error), privacy: .public)"
                )
                AgenTTYSentryService.addBreadcrumb(
                    message: "Relay connector maintenance failed",
                    category: "ssh.relay_connector",
                    level: "warning",
                    data: [
                        "generation": String(generation),
                        "error_type": String(reflecting: type(of: error)),
                    ]
                )
            }
        }
    }

    private func scheduleNotificationsProvisioning(generation: Int) {
        notificationsProvisionTask?.cancel()
        notificationsRefreshTask?.cancel()
        notificationsRefreshTask = nil
        notificationsProvisionTask = Task { [weak self] in
            await self?.configureNotifications(generation: generation)
        }
    }

    func retryNotificationSetup() {
        guard hostConnectionPhase == .connected else { return }
        scheduleNotificationsProvisioning(generation: connectionGeneration)
    }

    private func refreshNotificationPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationPermissionDenied = status == .denied
        updateNotificationIssue()
    }

    private func updateNotificationIssue() {
        let issue: AgenTTYNotificationIssue? = if notificationPermissionDenied {
            .permissionDenied
        } else if notificationHostSetupFailed {
            .hostSetupFailed
        } else {
            nil
        }
        guard issue != notificationIssue else { return }
        notificationIssue = issue
        notificationIssueDidChange?(issue)
    }

    private func configureNotifications(generation: Int) async {
        await refreshNotificationPermission()
        guard !Task.isCancelled,
              connectionGeneration == generation,
              let ssh,
              let connectionTarget = activeConnectionTarget else { return }

        EsmaLog.notifications.notice(
            "event=provision_start generation=\(generation) host=\(connectionTarget.host, privacy: .public)"
        )

        do {
            guard let relaySession = try await AgenTTYNotifyRelayClient.shared.issueRelaySession() else {
                EsmaLog.notifications.notice(
                    "event=provision_skip generation=\(generation) reason=push_not_ready"
                )
                return
            }

            try await AgenTTYNotificationHostProvisioner.provision(
                ssh: ssh,
                relaySession: relaySession
            )

            guard !Task.isCancelled, connectionGeneration == generation else { return }
            notificationHostSetupFailed = false
            updateNotificationIssue()
            scheduleNotificationsRefresh(
                expiresAtEpochSeconds: relaySession.expiresAtEpochSeconds,
                generation: generation
            )
            EsmaLog.notifications.notice(
                "event=provision_success generation=\(generation) expires_at=\(relaySession.expiresAtEpochSeconds)"
            )
        } catch {
            guard !Task.isCancelled, connectionGeneration == generation else { return }
            notificationHostSetupFailed = true
            updateNotificationIssue()
            EsmaLog.notifications.error(
                "event=provision_failure generation=\(generation) error=\(String(describing: error), privacy: .public)"
            )
            AgenTTYSentryService.capture(
                error: error,
                context: "notification_provisioning",
                data: [
                    "generation": String(generation),
                    "host": connectionTarget.host,
                ]
            )
        }
    }

    private func scheduleNotificationsRefresh(expiresAtEpochSeconds: Int, generation: Int) {
        notificationsRefreshTask?.cancel()

        let now = Date().timeIntervalSince1970
        let refreshDelay = max(
            minimumNotificationsRefreshDelay,
            TimeInterval(expiresAtEpochSeconds) - now - notificationsRefreshLeadTime
        )
        notificationsRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(refreshDelay))
            guard !Task.isCancelled else { return }
            await self?.configureNotifications(generation: generation)
        }
        EsmaLog.notifications.notice(
            "event=provision_refresh_scheduled generation=\(generation) refresh_in_seconds=\(Int(refreshDelay))"
        )
    }

    private func handleDisconnect(
        outcome: AgenTTYSSHTerminationOutcome,
        generation: Int,
        connectionTarget: AgenTTYConnectionTarget
    ) {
        guard connectionGeneration == generation else { return }
        endAnalyticsSSHSessionIfNeeded(outcome: outcome)

        // A direct-route connection that died from a network-class failure before
        // becoming ready means the direct path is suspect: forget the cached
        // route so the next attempt re-probes (and can fall back to relay).
        if !outcome.wasReady,
           activeRouteMode == .direct,
           outcome.category.isNetworkClass {
            AgenTTYConnectionRouteResolver.recordDirectRouteFailure(for: connectionTarget.hostID)
        }

        let diagnosticData = connectionDiagnosticData(outcome: outcome)
        endConnectionDiagnostics(outcome: "disconnected")
        let failedMethod = hostConnectionMethod
        clearTransportState()
        endBackgroundWarmHoldIfNeeded(reason: "transport_disconnected")

        let shouldTripCircuitBreaker = !outcome.wasReady
            && outcome.shouldReconnect
            && preReadyFailureCircuitBreaker.recordFailure(
                hostID: connectionTarget.hostID,
                authMode: Self.analyticsAuthMode(for: connectionTarget.authentication),
                category: outcome.category,
                at: Date()
            )
        let shouldPresentRecovery = !outcome.wasReady && (!outcome.shouldReconnect || shouldTripCircuitBreaker)
        let shouldReconnect = outcome.shouldReconnect && !shouldTripCircuitBreaker
        connectionProgress = nil
        if shouldReconnect, let activeHost {
            lastRetryFailure = AgenTTYSSHRetryFailure(
                outcome: outcome,
                method: failedMethod ?? .directMethod(for: activeHost),
                address: activeHost.address
            )
        }

        if shouldReconnect, isApplicationActive, activeConnectionTarget != nil {
            setHostConnectionPhase(.connecting)
        } else {
            setHostConnectionPhase(.disconnected)
        }
        emitStatusLine("[agentty] disconnected: \(outcome.rawReason)")
        EsmaLog.terminal.error(
            "ssh generation=\(generation) disconnected reason=\(outcome.rawReason, privacy: .public)"
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "SSH connection disconnected",
            category: "ssh.connection",
            level: shouldPresentRecovery ? "error" : "warning",
            data: diagnosticData
        )

        if shouldPresentRecovery {
            cancelReconnect()
            setConnectionRecoveryRequest(
                AgenTTYConnectionRecoveryRequest(hostID: connectionTarget.hostID, outcome: outcome)
            )
            emitStatusLine("[agentty] connection needs attention before retrying")
            AgenTTYSentryService.captureHandledError(
                message: "SSH connection requires manual recovery",
                context: "ssh_connection_recovery",
                data: diagnosticData
            )
            return
        }
        guard shouldReconnect else {
            emitStatusLine("[agentty] reconnect disabled until configuration is updated")
            return
        }
        guard isApplicationActive else {
            EsmaLog.terminal.info("deferring reconnect until app becomes active")
            return
        }
        scheduleReconnect()
    }

    func handleApplicationWillResignActive() {
        handleApplicationDeactivation(reason: "willResignActive")
    }

    func handleApplicationDidEnterBackground() {
        handleApplicationDeactivation(reason: "didEnterBackground")
    }

    private func handleApplicationDeactivation(reason: String) {
        isApplicationActive = false
        refreshReconnectScreen()
        if hasLiveTransport || hasPendingConnectionWork {
            beginBackgroundWarmHoldIfNeeded(reason: reason)
        }
    }

    func handleApplicationDidBecomeActive() {
        isApplicationActive = true
        endBackgroundWarmHoldIfNeeded(reason: "didBecomeActive")
        Task { [weak self] in await self?.refreshNotificationPermission() }
        refreshReconnectScreen()
        guard activeConnectionTarget != nil else { return }

        if hasLiveTransport {
            // The transport may have died silently while the app was inactive
            // (network switch during background), so probe it instead of
            // trusting the socket.
            verifyTransportLiveness(.foreground)
        } else if !hasPendingConnectionWork, connectionRecoveryRequest == nil {
            reconnectAttempt = 0
            maybeStartSSHConnection(reason: "app became active")
        }
        if hostConnectionPhase == .connected {
            pollShellState(tracksTitles: false)
        }
    }

    private var hasLiveTransport: Bool { ssh != nil || relayBridge != nil }
    private var hasPendingConnectionWork: Bool { connectPreflightTask != nil || reconnectWorkItem != nil }

    private func beginBackgroundWarmHoldIfNeeded(reason: String) {
        guard backgroundWarmHoldTask == .invalid else {
            EsmaLog.terminal.info(
                "background warm hold already active reason=\(reason, privacy: .public) remaining=\(UIApplication.shared.backgroundTimeRemaining, privacy: .public)s"
            )
            return
        }
        let taskID = UIApplication.shared.beginBackgroundTask(
            withName: "AgenTTY SSH Warm Hold"
        ) { [weak self] in
            self?.endBackgroundWarmHoldIfNeeded(reason: "expiration")
        }
        guard taskID != .invalid else {
            EsmaLog.terminal.error(
                "failed to begin background warm hold reason=\(reason, privacy: .public)"
            )
            return
        }
        backgroundWarmHoldTask = taskID
        EsmaLog.terminal.info(
            "began background warm hold reason=\(reason, privacy: .public) remaining=\(UIApplication.shared.backgroundTimeRemaining, privacy: .public)s"
        )
    }

    private func endBackgroundWarmHoldIfNeeded(reason: String) {
        guard backgroundWarmHoldTask != .invalid else { return }
        let taskID = backgroundWarmHoldTask
        backgroundWarmHoldTask = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
        EsmaLog.terminal.info(
            "ended background warm hold reason=\(reason, privacy: .public)"
        )
    }

    private func setHostConnectionPhase(_ phase: AgenTTYHostConnectionPhase) {
        guard hostConnectionPhase != phase else { return }
        hostConnectionPhase = phase
        hostConnectionPhaseDidChange?(phase)
        refreshReconnectScreen()
    }

    /// The in-terminal reconnect screen only owns the terminal while AgenTTY is
    /// retrying on its own. Manual recovery and permanently blocked states keep
    /// the recovery alert plus ordinary `[agentty]` status lines.
    private var reconnectScreenPhase: AgenTTYReconnectScreenPhase? {
        guard !hasNoHosts,
              activeConnectionTarget != nil,
              connectionRecoveryRequest == nil,
              hostConnectionPhase == .connecting else {
            return nil
        }
        if let reconnectRetryDeadline, reconnectRetryDeadline.timeIntervalSinceNow > 0 {
            return .waitingToRetry(attempt: reconnectAttempt, retryAt: reconnectRetryDeadline)
        }
        return .connecting(attempt: reconnectAttempt)
    }

    private func refreshReconnectScreen() {
        reconnectScreen.update(
            AgenTTYReconnectScreenInput(
                phase: reconnectScreenPhase,
                hostLabel: activeHost?.label ?? "",
                columns: latestWindowSize?.columns ?? 0,
                rows: latestWindowSize?.rows ?? 0,
                isAnimating: isApplicationActive,
                notice: lastRetryFailure.map {
                    AgenTTYSSHRecoveryGuidance.retryNotice(for: $0, networkSatisfied: networkPathObserver.isSatisfied)
                },
                progress: connectionProgress
            )
        )
    }

    private func setHostConnectionMethod(_ method: AgenTTYHostConnectionMethod?) {
        guard hostConnectionMethod != method else { return }
        hostConnectionMethod = method
        hostConnectionMethodDidChange?(method)
    }

    private func setConnectionRecoveryRequest(_ request: AgenTTYConnectionRecoveryRequest?) {
        guard connectionRecoveryRequest != request else { return }
        connectionRecoveryRequest = request
        connectionRecoveryRequestDidChange?(request)
        refreshReconnectScreen()
    }

    private func clearConnectionRecoveryRequest() {
        setConnectionRecoveryRequest(nil)
    }

    func dismissConnectionRecovery() {
        clearConnectionRecoveryRequest()
    }

    func retryConnectionRecovery() {
        lastRetryFailure = nil
        connectionProgress = nil
        preReadyFailureCircuitBreaker.reset()
        clearConnectionRecoveryRequest()
        reconnectAttempt = 0
        maybeStartSSHConnection(reason: "manual recovery retry")
    }

    private func scheduleReconnect() {
        guard activeConnectionTarget != nil else { return }
        reconnectAttempt += 1
        let delaySeconds = 1 << min(reconnectAttempt - 1, 3)
        let attempt = reconnectAttempt

        emitStatusLine("[agentty] reconnecting in \(delaySeconds)s (attempt \(attempt))...")
        EsmaLog.terminal.info("scheduling reconnect attempt=\(attempt) delay=\(delaySeconds)s")
        reconnectRetryDeadline = Date().addingTimeInterval(TimeInterval(delaySeconds))
        refreshReconnectScreen()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.maybeStartSSHConnection(reason: "reconnect attempt \(attempt)")
        }
        cancelReconnect()
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delaySeconds), execute: work)
    }

    private func cancelReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func beginConnectionDiagnostics(reason: String) {
        let id = connectionSignposter.makeSignpostID()
        connectionSignpost = (
            id: id,
            state: connectionSignposter.beginInterval("SSH Connection", id: id),
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "SSH connection started",
            category: "ssh.connection",
            level: "info",
            data: [
                "generation": String(connectionGeneration),
                "reason": reason,
            ]
        )
    }

    private func recordResolvedRoute() {
        if let connectionSignpost {
            connectionSignposter.emitEvent("SSH Route Resolved", id: connectionSignpost.id)
        }
        EsmaLog.terminal.info(
            "ssh route resolved generation=\(self.connectionGeneration) route=\(self.routeDescription, privacy: .public) elapsed_ms=\(self.connectionElapsedMilliseconds)"
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "SSH route resolved",
            category: "ssh.connection",
            level: "info",
            data: connectionDiagnosticData()
        )
    }

    private func endConnectionDiagnostics(outcome: String) {
        guard let connectionSignpost else { return }
        connectionSignposter.endInterval("SSH Connection", connectionSignpost.state)
        EsmaLog.terminal.info(
            "ssh connection interval ended generation=\(self.connectionGeneration) outcome=\(outcome, privacy: .public) elapsed_ms=\(self.connectionElapsedMilliseconds)"
        )
        self.connectionSignpost = nil
    }

    private var connectionElapsedMilliseconds: UInt64 {
        connectionSignpost.map { EsmaDiagnostics.elapsedMilliseconds(since: $0.startedAtNanoseconds) } ?? 0
    }

    private var routeDescription: String {
        switch activeRouteMode {
        case .direct: "direct"
        case .relay: "relay"
        case nil: "unresolved"
        }
    }

    private func connectionDiagnosticData(outcome: AgenTTYSSHTerminationOutcome? = nil) -> [String: String] {
        var data = [
            "generation": String(connectionGeneration),
            "route": routeDescription,
            "elapsed_ms": String(connectionElapsedMilliseconds),
        ]
        if let outcome {
            data["disconnect_category"] = outcome.category.analyticsValue.rawValue
            data["failure_stage"] = outcome.failureStage?.analyticsValue.rawValue ?? "none"
            data["was_ready"] = String(outcome.wasReady)
        }
        return data
    }

    private func closeAndClearSSH(localCloseReason: String = "local_close") {
        let wasReady = analyticsSSHSession?.wasReady ?? (hostConnectionPhase == .connected)
        endAnalyticsSSHSessionIfNeeded(
            outcome: AgenTTYSSHTerminationOutcome(
                category: .localClose,
                failureStage: wasReady ? .postReadySession : nil,
                rawReason: localCloseReason,
                wasReady: wasReady,
                shouldReconnect: false
            )
        )
        clearTransportState()
    }

    private func clearTransportState() {
        livenessTask?.cancel()
        livenessTask = nil
        deadPathTask?.cancel()
        deadPathTask = nil
        terminalOutput.rejectInbound()
        connectPreflightTask?.cancel()
        connectPreflightTask = nil
        notificationsProvisionTask?.cancel()
        notificationsProvisionTask = nil
        notificationsRefreshTask?.cancel()
        notificationsRefreshTask = nil
        relayConnectorMaintenanceTask?.cancel()
        relayConnectorMaintenanceTask = nil
        endConnectionDiagnostics(outcome: "transport_cleared")
        if tmuxShellSwipeInFlight {
            queuedTmuxShellSwipes.removeAll()
            tmuxShellSwipesDidEnd?()
        }
        if let shortcutShellCommandExecution {
            shortcutShellCommandExecution.completion(false)
            self.shortcutShellCommandExecution = nil
        }
        cancelShellPolling()
        cancelShellTitleGenerationTasks()
        lastPublishedShellStateSignature = nil
        lastPublishedActiveShellContextSignature = nil
        shellContextBranchLookupInFlight = nil
        setHostConnectionMethod(nil)
        ssh?.close()
        ssh = nil
        relayBridge?.close()
        relayBridge = nil
        activeRouteMode = nil
    }

    private func endAnalyticsSSHSessionIfNeeded(outcome: AgenTTYSSHTerminationOutcome) {
        guard let current = analyticsSSHSession else { return }
        analyticsSSHSession = nil
        let sessionDuration = Date().timeIntervalSince(current.startedAt)
        let analyticsClient = self.analyticsClient
        Task {
            await analyticsClient.recordSSHSessionCompleted(
                AgenTTYAnalyticsSSHSessionCompletedEvent(
                    sessionID: current.sessionID,
                    hostID: current.hostID,
                    duration: sessionDuration,
                    wasReady: current.wasReady,
                    disconnectCategory: outcome.category.analyticsValue,
                    disconnectReason: outcome.rawReason,
                    failureStage: outcome.failureStage?.analyticsValue
                        ?? (current.wasReady ? .postReadySession : nil),
                    hadTerminalInput: current.inputEventCount > 0,
                    inputEventCount: current.inputEventCount,
                    authMode: current.authMode
                )
            )
        }
    }

    private func handleTmuxShellSwipeCommandResult(
        direction: TerminalShellSwipeDirection,
        result: SSHCommandResult
    ) {
        guard tmuxShellSwipeInFlight else { return }
        let directionDescription = direction == .forward ? "forward" : "backward"

        guard case .success(let output) = result else {
            EsmaLog.terminal.error(
                "tmux shell swipe failed direction=\(directionDescription, privacy: .public) error=\(String(describing: result), privacy: .public)"
            )
            terminalDataDidUpdate?()
            // Same escalation as a failed poll: a failed interactive command on
            // a "connected" transport probes, and probe failure reconnects.
            verifyTransportLiveness(.swipe)
            finishTmuxShellSwipe(shouldPollShellState: true)
            return
        }

        let windows = Self.parseTmuxWindowStates(from: output)
        publishShellState(from: windows)
        // Ensures curtain fade can proceed even if inbound bytes landed
        // while tmuxShellSwipeInFlight was still true.
        terminalDataDidUpdate?()
        guard !windows.isEmpty else {
            EsmaLog.terminal.error(
                "tmux shell swipe failed direction=\(directionDescription, privacy: .public): command returned no windows"
            )
            finishTmuxShellSwipe(shouldPollShellState: true)
            return
        }

        finishTmuxShellSwipe(shouldPollShellState: false)
    }

    func selectTmuxWindow(id windowId: Int) {
        guard let ssh else {
            EsmaLog.terminal.error("selectTmuxWindow failed: ssh unavailable")
            return
        }
        shellSelectionRevision &+= 1
        let command = Self.tmuxSelectWindowCommand(windowID: windowId)
        let timeout = interactiveTmuxCommandTimeout
        Task { [weak self] in
            let result = await ssh.runCommand(command, timeout: timeout)
            guard let self, self.ssh === ssh else { return }
            if case .success = result {
                EsmaLog.terminal.info("selectTmuxWindow succeeded windowId=\(windowId)")
            } else {
                EsmaLog.terminal.error("selectTmuxWindow failed windowId=\(windowId)")
                self.verifyTransportLiveness(.select)
            }
            self.pollShellState(tracksTitles: false)
        }
    }

    func createTmuxWindowAndSelect() {
        guard let ssh else {
            EsmaLog.terminal.error("createTmuxWindowAndSelect failed: ssh unavailable")
            return
        }

        shellSelectionRevision &+= 1
        let command = Self.tmuxCreateWindowAndSelectCommand(
            reuseRightmostWorkingDirectory: NewShellWorkingDirectorySetting.persistedValue()
        )
        let timeout = interactiveTmuxCommandTimeout
        Task { [weak self] in
            let result = await ssh.runCommand(command, timeout: timeout)
            guard let self, self.ssh === ssh else { return }
            guard case .success(let output) = result else {
                EsmaLog.terminal.error("createTmuxWindowAndSelect failed")
                self.verifyTransportLiveness(.create)
                self.pollShellState(tracksTitles: false)
                return
            }

            self.publishShellState(from: Self.parseTmuxWindowStates(from: output))
            self.pollShellState(tracksTitles: false)
        }
    }

    func enqueueShortcutShellCommand(
        requestID: UUID,
        hostID: UUID,
        command: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard shortcutShellCommandExecution?.requestID != requestID,
              !pendingShortcutShellCommands.contains(where: { $0.requestID == requestID }) else {
            return
        }
        pendingShortcutShellCommands.append(
            AgenTTYPendingShortcutShellCommand(
                requestID: requestID,
                hostID: hostID,
                command: command,
                completion: completion
            )
        )
        processPendingShortcutShellCommands()
    }

    private func processPendingShortcutShellCommands() {
        guard shortcutShellCommandExecution == nil,
              hostConnectionPhase == .connected,
              let ssh,
              let request = pendingShortcutShellCommands.first,
              activeConnectionTarget?.hostID == request.hostID else {
            return
        }

        pendingShortcutShellCommands.removeFirst()
        shellSelectionRevision &+= 1
        shortcutShellCommandExecution = request
        let command = Self.tmuxCreateWindowAndRunCommand(
            request.command,
            reuseRightmostWorkingDirectory: NewShellWorkingDirectorySetting.persistedValue()
        )
        Task { [weak self] in
            let result = await ssh.runCommand(command)
            guard let self,
                  self.shortcutShellCommandExecution?.requestID == request.requestID else {
                return
            }
            self.shortcutShellCommandExecution = nil

            switch result {
            case .success(let output):
                self.publishShellState(from: Self.parseTmuxWindowStates(from: output))
                self.pollShellState(tracksTitles: false)
                request.completion(true)
            case .failure(let failure):
                EsmaLog.terminal.error(
                    "shortcut shell command failed host_id=\(request.hostID.uuidString, privacy: .public) error=\(failure.localizedDescription, privacy: .private(mask: .hash))"
                )
                self.emitStatusLine("[agentty] failed to start the shortcut command in a new shell")
                self.pollShellState(tracksTitles: false)
                request.completion(false)
            }

            self.processPendingShortcutShellCommands()
        }
    }

    private func discardPendingShortcutShellCommands(notFor hostID: UUID?) {
        let droppedCommands = pendingShortcutShellCommands.filter { $0.hostID != hostID }
        pendingShortcutShellCommands.removeAll { $0.hostID != hostID }
        for command in droppedCommands {
            command.completion(false)
        }
        if !droppedCommands.isEmpty {
            EsmaLog.terminal.info(
                "dropped queued shortcut shell commands after host change count=\(droppedCommands.count)"
            )
        }
    }

    private func sendFallbackBytes(_ bytes: [UInt8], for session: SSHClientSession) {
        guard ssh === session, !bytes.isEmpty else { return }
        session.send(Data(bytes))
    }

    private static func remoteClipboardImagePath(preferredExtension: String) -> String {
        let filteredScalars = preferredExtension.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        let ext = filteredScalars.isEmpty ? "png" : String(String.UnicodeScalarView(filteredScalars))
        return "/tmp/agentty-clipboard-\(UUID().uuidString).\(ext)"
    }

    private static let noHostsOnboardingLines = [
        "",
        " __        __   _                              _          ",
        " \\ \\      / /__| | ___ ___  _ __ ___   ___    | |_ ___    ",
        "  \\ \\ /\\ / / _ \\ |/ __/ _ \\| '_ ` _ \\ / _ \\   | __/ _ \\   ",
        "   \\ V  V /  __/ | (_| (_) | | | | | |  __/   | || (_) |  ",
        "    \\_/\\_/ \\___|_|\\___\\___/|_| |_| |_|\\___|    \\__\\___/   ",
        "",
        " █████   ██████  ███████ ███   ██ ████████ ████████ ██    ██",
        "██   ██ ██       ██      ████  ██    ██       ██     ██  ██ ",
        "███████ ██   ███ █████   ██ ██ ██    ██       ██      ████  ",
        "██   ██ ██    ██ ██      ██  ████    ██       ██       ██   ",
        "██   ██  ██████  ███████ ██   ███    ██       ██       ██   ",
        "",
        "Please add a host to get started.",
        "Tap the menu button in the top-left, then open Hosts."
    ]

    private func emitStatusLine(_ line: String) {
        guard latestWindowSize != nil else {
            pendingStatusLines.append(line)
            return
        }

        EsmaLog.terminal.info("status line: \(line, privacy: .public)")
        // The reconnect screen owns the whole terminal while it is up; letting
        // status lines through would scroll the centered block apart.
        guard !reconnectScreen.isPresenting else { return }
        terminalOutput.write(Data("\u{1B}[0m\(line)\u{1B}[0m\r\n".utf8))
    }

    private func renderNoHostsOnboardingIfNeeded() {
        guard hasNoHosts, let size = latestWindowSize,
              renderedOnboardingSize?.columns != size.columns || renderedOnboardingSize?.rows != size.rows else { return }

        renderedOnboardingSize = size
        let lines = Self.noHostsOnboardingLines
        let topPadding = String(repeating: "\r\n", count: max((size.rows - lines.count) / 2, 0))
        let block = lines
            .map { AgenTTYReconnectScreenRenderer.centered($0, columns: size.columns) }
            .joined(separator: "\r\n")
        terminalOutput.write(Data("\u{1B}[2J\u{1B}[H\u{1B}[0m\(topPadding)\(block)\r\n\u{1B}[0m".utf8))
    }

    private func performSyntheticFocusRefreshPass(reason: SyntheticFocusRefreshReason) {
        guard let latestWindowSize, let ssh else { return }
        ssh.updateWindowSize(latestWindowSize)
        unsafe runtime.render(surface: surface)
        if reason == .themeChange {
            emitSyntheticFocusPulse()
        }
    }

    private func emitSyntheticFocusPulse() {
        // Focus bytes may only travel once the tmux attach is up. Bytes sent
        // while connecting are queued and flushed exactly when the bootstrap
        // starts, so an ESC[O can reach the tmux server's tty before the
        // attaching client has a session bound — tmux (through master) derefs
        // c->session->curw for focus events without a null check and the
        // whole server segfaults, killing every shell.
        guard hostConnectionPhase == .connected else { return }
        ssh?.send(Data("\u{1B}[O".utf8))
        ssh?.send(Data("\u{1B}[I".utf8))
    }

    private func shouldAdoptConnectionTargetWithoutReconnect(
        current: AgenTTYConnectionTarget,
        next: AgenTTYConnectionTarget
    ) -> Bool {
        guard ssh != nil else { return false }
        guard current.hostID == next.hostID,
              current.host == next.host,
              current.username == next.username,
              current.port == next.port else {
            return false
        }

        if case .passwordBootstrap(let currentTargetKeyID, _) = current.authentication,
           case .key(let nextKeyID) = next.authentication,
           currentTargetKeyID == nextKeyID {
            EsmaLog.terminal.info(
                "adopting converted key auth for live ssh session host=\(next.host, privacy: .public)"
            )
            return true
        }

        return false
    }

    private func runPasswordBootstrapIfNeeded(
        ssh: SSHClientSession,
        connectionTarget: AgenTTYConnectionTarget,
        generation: Int
    ) async throws {
        guard case .passwordBootstrap(let targetKeyID, let credentialID) = connectionTarget.authentication else {
            return
        }

        let authorizedKeyLine = try await keyStore.authorizedKeyLineFromPrivateKey(for: targetKeyID)
        try await AgenTTYSSHAuthorizedKeysInstaller.install(authorizedKeyLine: authorizedKeyLine, using: ssh)

        guard connectionGeneration == generation else {
            return
        }

        _ = hostStore.updateHostAuthentication(id: connectionTarget.hostID, authentication: .key(targetKeyID))
        do {
            try passwordStore.deletePassword(for: credentialID)
        } catch {
            EsmaLog.terminal.error(
                "failed clearing bootstrap password credential_id=\(credentialID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }

        emitStatusLine("[agentty] converted password bootstrap to key auth")
    }

    private static func analyticsAuthMode(
        for authentication: AgenTTYConnectionAuthentication
    ) -> AgenTTYAnalyticsSSHAuthMode {
        switch authentication {
        case .key:
            .key
        case .passwordBootstrap:
            .passwordBootstrap
        }
    }

    private func startShellPolling() {
        cancelShellPolling()
        shellTitleObservationsByWindowID.removeAll(keepingCapacity: true)
        let work = DispatchWorkItem { [weak self] in
            self?.pollShellState(tracksTitles: true)
        }
        shellPollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + initialShellPollDelay, execute: work)
    }

    private func cancelShellPolling() {
        shellPollWorkItem?.cancel()
        shellPollWorkItem = nil
        shellPollTicksSinceTitleTracking = 0
        cancelImmediateShellPolls()
    }

    private func pollShellState(tracksTitles: Bool) {
        guard let ssh else {
            cancelShellPolling()
            return
        }

        if tracksTitles {
            shellPollTicksSinceTitleTracking = 0
        }

        let selectionRevision = shellSelectionRevision
        let timeout = interactiveTmuxCommandTimeout
        Task { [weak self] in
            let result = await ssh.runCommand(Self.tmuxListWindowsCommand, timeout: timeout)
            guard let self, self.ssh === ssh else { return }

            switch result {
            case .success(let output):
                guard !self.tmuxShellSwipeInFlight, self.shellSelectionRevision == selectionRevision else { break }
                let windows = Self.parseTmuxWindowStates(from: output)
                self.publishShellState(from: windows)
                if tracksTitles {
                    self.updateShellTitleTracking(for: windows)
                }
            case .failure:
                // A failed/timed-out poll on a "connected" transport is the
                // first sign of a silently dead socket. Escalate to a probe;
                // probe failure forces an immediate reconnect.
                self.verifyTransportLiveness(.poll)
            }

            self.scheduleNextShellPoll()
        }
    }

    private func publishShellState(from windows: [TmuxWindowState]) {
        guard !windows.isEmpty else { return }
        let activePosition = windows.firstIndex(where: \.isActive) ?? 0
        let activeWindow = windows[activePosition]
        let signature = ShellStateSignature(
            windowIds: windows.map(\.id),
            activePosition: activePosition,
            activePaneID: activeWindow.activePaneID
        )
        if lastPublishedShellStateSignature != signature {
            lastPublishedShellStateSignature = signature
            shellStateDidChange?(signature.activePosition, signature.windowIds)
            publishKnownShellTitles(for: signature.windowIds)
        }
        for window in windows {
            shellWorkingDirectoryDidChange?(window.id, window.workingDirectoryPath)
        }
        publishActiveShellContext(windowID: activeWindow.id, workingDirectoryPath: activeWindow.workingDirectoryPath)
        refreshBranch(forWorkingDirectoryPath: activeWindow.workingDirectoryPath)
    }

    private func publishActiveShellContext(windowID: Int, workingDirectoryPath: String) {
        let signature = ActiveShellContextSignature(
            windowID: windowID,
            workingDirectoryPath: workingDirectoryPath,
            branchName: shellContextBranchByWorkingDirectory[workingDirectoryPath]
        )
        guard signature != lastPublishedActiveShellContextSignature else { return }
        lastPublishedActiveShellContextSignature = signature
        activeShellContextDidChange?(windowID, workingDirectoryPath, signature.branchName)
    }

    private func refreshBranch(forWorkingDirectoryPath path: String) {
        guard let ssh, !path.isEmpty, shellContextBranchLookupInFlight != path else { return }
        let now = Date()
        if let lastLookup = shellContextLastLookupDateByWorkingDirectory[path],
           now.timeIntervalSince(lastLookup) < shellContextBranchRefreshInterval {
            return
        }
        shellContextBranchLookupInFlight = path
        shellContextLastLookupDateByWorkingDirectory[path] = now

        Task { [weak self] in
            let result = await ssh.runCommand(Self.gitBranchCommand(forWorkingDirectoryPath: path))
            guard let self, self.ssh === ssh, self.shellContextBranchLookupInFlight == path else { return }
            self.shellContextBranchLookupInFlight = nil
            let branch = (try? result.get())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.shellContextBranchByWorkingDirectory[path] = branch.isEmpty ? nil : branch

            if let active = self.lastPublishedActiveShellContextSignature, active.workingDirectoryPath == path {
                self.publishActiveShellContext(windowID: active.windowID, workingDirectoryPath: path)
            }
        }
    }

    private func updateShellTitleTracking(for windows: [TmuxWindowState]) {
        guard !windows.isEmpty, let hostID = activeHost?.id else { return }

        let now = Date()
        var didMutateState = false
        let liveWindowIDs = Set(windows.map(\.id))
        shellTitleObservationsByWindowID = shellTitleObservationsByWindowID.filter { liveWindowIDs.contains($0.key) }

        for window in windows {
            guard let sessionCreated = window.sessionCreated else { continue }

            let identity: ShellTitleIdentity
            let progress: Int
            let milestone: Int
            let sourceRevision: Int

            if let provider = window.agentTitleProvider,
               let providerSessionID = window.agentTitleSessionID,
               let completedTurnCount = window.agentCompletedTurnCount,
               let agentTitleRevision = window.agentTitleRevision {
                identity = ShellTitleIdentity(
                    hostID: hostID,
                    sessionCreated: sessionCreated,
                    windowID: window.id,
                    provider: provider,
                    providerSessionID: providerSessionID
                )
                progress = max(completedTurnCount, 0)
                milestone = Self.shellTitleTurnMilestone(for: progress)
                sourceRevision = max(agentTitleRevision, 0)
            } else if window.hasAnyAgentTitleMetadata || window.alternateScreenActive {
                if shellTitleObservationsByWindowID.removeValue(forKey: window.id) != nil {
                    shellTitleDidChange?(window.id, "")
                }
                continue
            } else {
                identity = ShellTitleIdentity(
                    hostID: hostID,
                    sessionCreated: sessionCreated,
                    windowID: window.id,
                    provider: ShellTitleIdentity.plainShellProvider,
                    providerSessionID: ShellTitleIdentity.plainShellProvider
                )
                progress = window.lineCount
                milestone = Self.shellTitleLineMilestone(for: progress)
                sourceRevision = progress
            }

            let previousObservation = shellTitleObservationsByWindowID.updateValue(
                ShellTitleObservation(identity: identity, sourceRevision: sourceRevision),
                forKey: window.id
            )
            var state = shellTitleStatesByIdentity[identity] ?? ShellTitleState(
                latestProgress: progress,
                lastGeneratedMilestone: 0,
                title: "",
                consecutiveFailureCount: 0,
                retryAfter: nil,
                updatedAt: now
            )

            if progress < state.latestProgress {
                state.lastGeneratedMilestone = 0
                state.consecutiveFailureCount = 0
                state.retryAfter = nil
                didMutateState = true
            }
            if state.latestProgress != progress {
                state.latestProgress = progress
                state.updatedAt = now
                didMutateState = true
            }
            shellTitleStatesByIdentity[identity] = state

            if previousObservation?.identity != identity {
                shellTitleDidChange?(window.id, state.title)
            }

            guard Self.shouldScheduleShellTitleGeneration(
                currentMilestone: milestone,
                lastGeneratedMilestone: state.lastGeneratedMilestone,
                retryAfter: state.retryAfter,
                now: now
            ) else {
                continue
            }
            guard shellTitleAIEnabled, shellTitleGenerationTasksByIdentity[identity] == nil else { continue }

            startShellTitleGeneration(
                ShellTitleGenerationRequest(
                    identity: identity,
                    milestone: milestone,
                    sourceRevision: sourceRevision,
                    connectionGeneration: connectionGeneration,
                    currentTitle: state.title
                )
            )
        }

        if didMutateState {
            scheduleShellTitlePersistence()
        }
    }

    private func publishKnownShellTitles(for windowIDs: [Int]) {
        for windowID in windowIDs {
            guard let identity = shellTitleObservationsByWindowID[windowID]?.identity,
                  let title = shellTitleStatesByIdentity[identity]?.title else {
                continue
            }
            shellTitleDidChange?(windowID, title)
        }
    }

    private func startShellTitleGeneration(_ request: ShellTitleGenerationRequest) {
        guard let ssh else { return }

        shellTitleGenerationTasksByIdentity[request.identity] = Task { [weak self] in
            let context = await Self.shellTitleContext(for: request.identity, using: ssh)
            guard let self else { return }
            var title: String?
            if let context {
                title = await self.generateShellTitle(from: context, currentTitle: request.currentTitle)
            }
            self.finishShellTitleGeneration(request: request, title: title)
        }
    }

    private static func shellTitleContext(
        for identity: ShellTitleIdentity,
        using ssh: SSHClientSession
    ) async -> String? {
        let isPlainShell = identity.provider == ShellTitleIdentity.plainShellProvider
        let command = isPlainShell
            ? tmuxCapturePaneTailCommand(windowID: identity.windowID)
            : shellTitleHostStateCommand(sessionCreated: identity.sessionCreated, windowID: identity.windowID)
        guard case .success(let output) = await ssh.runCommand(command) else { return nil }
        let context = await isPlainShell ? output : shellTitleContext(fromHostStateJSON: output)
        let trimmed = context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func finishShellTitleGeneration(request: ShellTitleGenerationRequest, title: String?) {
        shellTitleGenerationTasksByIdentity[request.identity] = nil

        let windowID = request.identity.windowID
        let currentObservation = shellTitleObservationsByWindowID[windowID]
        guard Self.isShellTitleGenerationResultCurrent(
            requestIdentity: request.identity,
            requestRevision: request.sourceRevision,
            requestConnectionGeneration: request.connectionGeneration,
            currentIdentity: currentObservation?.identity,
            currentRevision: currentObservation?.sourceRevision,
            currentConnectionGeneration: connectionGeneration
        ), var state = shellTitleStatesByIdentity[request.identity] else {
            return
        }

        let now = Date()
        if let title {
            state.lastGeneratedMilestone = max(state.lastGeneratedMilestone, request.milestone)
            state.consecutiveFailureCount = 0
            state.retryAfter = nil
            if title != state.title {
                state.title = title
                shellTitleDidChange?(windowID, title)
            }
        } else {
            state.consecutiveFailureCount += 1
            state.retryAfter = now.addingTimeInterval(
                Self.shellTitleRetryDelay(consecutiveFailureCount: state.consecutiveFailureCount)
            )
        }
        state.updatedAt = now
        shellTitleStatesByIdentity[request.identity] = state
        scheduleShellTitlePersistence()
    }

    private func generateShellTitle(from shellText: String, currentTitle: String) async -> String? {
        let characterLimit = shellTitleCharacterLimit
        let model = shellTitleGenerationModel
        do {
            let generated = try await AgenTTYLLMClient.generateShellTitle(
                from: shellText,
                model: model,
                maxCharacters: characterLimit,
                currentTitle: currentTitle
            )
            let title = Self.sanitizeShellTitle(generated, maxCharacters: characterLimit)
            return title.isEmpty ? nil : title
        } catch {
            let errorSummary = Self.logErrorSummary(error)
            EsmaLog.terminal.error(
                "shell title generation failed provider=gemini model=\(model, privacy: .public) error=\(errorSummary, privacy: .public)"
            )
            NotificationCenter.default.post(
                name: .shellTitleGenerationFailed,
                object: nil,
                userInfo: ["error": "[gemini/\(model)] \(errorSummary)"]
            )
            return nil
        }
    }

    private func scheduleShellTitlePersistence() {
        shellTitlePersistWorkItem?.cancel()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persistShellTitleStates()
            self.shellTitlePersistWorkItem = nil
        }
        shellTitlePersistWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + shellTitlePersistenceDebounce,
            execute: work
        )
    }

    private func persistShellTitleStates() {
        ShellTitlePersistence.saveStates(shellTitleStatesByIdentity)
    }

    private func trimPersistedShellTitles(to maxCharacters: Int) {
        var didMutateState = false
        for (identity, state) in shellTitleStatesByIdentity {
            let trimmedTitle = Self.sanitizeShellTitle(state.title, maxCharacters: maxCharacters)
            guard trimmedTitle != state.title else { continue }
            var updatedState = state
            updatedState.title = trimmedTitle
            updatedState.updatedAt = Date()
            shellTitleStatesByIdentity[identity] = updatedState
            if shellTitleObservationsByWindowID[identity.windowID]?.identity == identity {
                shellTitleDidChange?(identity.windowID, trimmedTitle)
            }
            didMutateState = true
        }
        if didMutateState {
            scheduleShellTitlePersistence()
        }
    }

    private func cancelShellTitleGenerationTasks() {
        for task in shellTitleGenerationTasksByIdentity.values {
            task.cancel()
        }
        shellTitleGenerationTasksByIdentity.removeAll(keepingCapacity: false)
    }

    private func scheduleNextShellPoll() {
        shellPollTicksSinceTitleTracking += 1
        let tracksTitles = shellPollTicksSinceTitleTracking > shellTitlePollCadence
        let work = DispatchWorkItem { [weak self] in
            self?.pollShellState(tracksTitles: tracksTitles)
        }
        shellPollWorkItem?.cancel()
        shellPollWorkItem = work
        let interval = isApplicationActive ? shellPollInterval : backgroundShellPollInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func scheduleImmediateShellPollingIfNeeded(for data: Data) {
        guard data.contains(0x04), ssh != nil else { return }
        // Ctrl+D often closes the active tmux window. Run a short burst of refresh polls so
        // the shell indicator updates immediately instead of waiting for the next periodic poll.
        cancelImmediateShellPolls()
        for (delay, tracksTitles) in [(0.12, false), (0.35, false), (0.75, true)] {
            let work = DispatchWorkItem { [weak self] in
                self?.pollShellState(tracksTitles: tracksTitles)
            }
            shellImmediatePollWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelImmediateShellPolls() {
        for work in shellImmediatePollWorkItems {
            work.cancel()
        }
        shellImmediatePollWorkItems.removeAll()
    }
}

extension Notification.Name {
    static let shellTitleGenerationFailed = Notification.Name("dev.tuist.agentty.shellTitleGenerationFailed")
}
